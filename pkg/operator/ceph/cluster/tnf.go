/*
Copyright 2026 The Rook Authors. All rights reserved.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

	http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

// Package cluster to manage a Ceph cluster.
//
// This file holds the downstream-only out-of-service node fencing ("TNF") logic. It is kept in a
// single file so the change is self-contained and easy to carry on top of upstream: the upstream
// files (cluster.go, predicate.go, controller.go, watcher.go) only keep the minimal hooks that call
// into the helpers defined here.
package cluster

import (
	"strconv"

	"github.com/pkg/errors"
	cephclient "github.com/rook/rook/pkg/daemon/ceph/client"
	"github.com/rook/rook/pkg/operator/ceph/cluster/osd"
	"github.com/rook/rook/pkg/operator/k8sutil"
	"github.com/rook/rook/pkg/util/log"
	corev1 "k8s.io/api/core/v1"
	"sigs.k8s.io/controller-runtime/pkg/client"
)

// taintNodeOutOfService is the taint key that an admin (or external tooling) applies to a node
// that has been shut down non-gracefully, to signal that its workloads can be forcefully detached
// and rescheduled elsewhere. The canonical form of the taint is
// `node.kubernetes.io/out-of-service=nodeshutdown:NoExecute`.
// see: https://kubernetes.io/docs/concepts/architecture/nodes/#non-graceful-node-shutdown
const taintNodeOutOfService = "node.kubernetes.io/out-of-service"

// nodeHasOutOfServiceTaint returns true if the given node carries the
// `node.kubernetes.io/out-of-service` taint with the `NoExecute` effect. This taint is applied when
// a node is shut down non-gracefully so that its workloads can be forcefully detached and
// rescheduled elsewhere (e.g. `node.kubernetes.io/out-of-service=nodeshutdown:NoExecute`).
func nodeHasOutOfServiceTaint(node *corev1.Node) bool {
	for _, taint := range node.Spec.Taints {
		if taint.Key == taintNodeOutOfService && taint.Effect == corev1.TaintEffectNoExecute {
			return true
		}
	}
	return false
}

// reconcileOnOutOfServiceTaint reports whether a node event should trigger a reconcile because the
// node carries the out-of-service taint (e.g. node.kubernetes.io/out-of-service=nodeshutdown:NoExecute).
// This is the non-graceful node shutdown case: the node (and its OSD processes) is gone, so the
// reconcile loop marks the OSDs on that node down in Ceph (retrying on failure), letting Ceph start
// recovery without waiting for the mon heartbeat grace period to expire. The fence code is
// idempotent, so there is no need to detect the add transition; any tainted node is handled.
func reconcileOnOutOfServiceTaint(node *corev1.Node) bool {
	if nodeHasOutOfServiceTaint(node) {
		log.NamespacedInfo(node.GetNamespace(), logger, "node %q has the out-of-service taint, triggering reconcile to mark its OSDs down", node.GetName())
		return true
	}
	return false
}

// isTNFCluster reports whether the cluster is a two-node fencing (TNF) cluster. TNF clusters are
// identified by a configured floating mon.
func (c *cluster) isTNFCluster() bool {
	return c.Spec.Mon.FloatingMon.Name != ""
}

// fenceOutOfServiceNodes marks down the OSDs running on every node that carries the out-of-service
// taint (node.kubernetes.io/out-of-service=nodeshutdown:NoExecute). This is the non-graceful node
// shutdown case: the OSD processes on the node are gone, so marking them down immediately lets Ceph
// start recovery without waiting for the mon heartbeat grace period to expire.
//
// The OSDs on a node are found from the OSD pods scheduled there (spec.nodeName). This is correct for
// both host-based and portable (PVC) OSDs; the CRUSH host name cannot be used because for a portable
// OSD it is the PVC name rather than the node name.
//
// It is a no-op for non-TNF clusters. It is called from the orchestration once the mons are up (so
// Ceph is reachable) but before the slower mgr/osd orchestration, so recovery starts fast. On
// failure it returns an error so the reconcile is requeued and retried.
func (c *cluster) fenceOutOfServiceNodes() error {
	if !c.isTNFCluster() {
		return nil
	}

	nodes := &corev1.NodeList{}
	if err := c.context.Client.List(c.ClusterInfo.Context, nodes); err != nil {
		return errors.Wrap(err, "failed to list nodes to check for the out-of-service taint")
	}

	// Collect the names of the nodes carrying the out-of-service taint.
	outOfServiceNodes := map[string]bool{}
	for i := range nodes.Items {
		if nodeHasOutOfServiceTaint(&nodes.Items[i]) {
			outOfServiceNodes[nodes.Items[i].Name] = true
		}
	}
	if len(outOfServiceNodes) == 0 {
		return nil
	}

	// List the OSD pods so we can find which OSDs are running on the out-of-service nodes.
	pods := &corev1.PodList{}
	listOpts := []client.ListOption{
		client.InNamespace(c.Namespace),
		client.MatchingLabels{k8sutil.AppAttr: osd.AppName},
	}
	if err := c.context.Client.List(c.ClusterInfo.Context, pods, listOpts...); err != nil {
		return errors.Wrap(err, "failed to list OSD pods to fence out-of-service nodes")
	}

	clusterInfo := cephclient.AdminClusterInfo(c.ClusterInfo.Context, c.Namespace, c.namespacedName.Name)

	markDownFailed := false
	for i := range pods.Items {
		pod := &pods.Items[i]
		if !outOfServiceNodes[pod.Spec.NodeName] {
			continue
		}

		osdIDStr, ok := pod.Labels[osd.OsdIdLabelKey]
		if !ok {
			logger.Warningf("OSD pod %q on out-of-service node %q has no %q label, skipping", pod.Name, pod.Spec.NodeName, osd.OsdIdLabelKey)
			continue
		}
		osdID, err := strconv.Atoi(osdIDStr)
		if err != nil {
			logger.Warningf("failed to parse OSD id %q from pod %q. %v", osdIDStr, pod.Name, err)
			continue
		}

		logger.Infof("marking osd.%d down because its node %q has the out-of-service taint", osdID, pod.Spec.NodeName)
		if err := cephclient.OSDDown(c.context, clusterInfo, osdID); err != nil {
			logger.Errorf("failed to mark osd.%d down on out-of-service node %q. %v", osdID, pod.Spec.NodeName, err)
			markDownFailed = true
		}
	}

	if markDownFailed {
		return errors.New("failed to mark down OSDs on one or more out-of-service nodes")
	}

	return nil
}
