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

package cluster

import (
	"context"
	"testing"

	"github.com/pkg/errors"
	cephv1 "github.com/rook/rook/pkg/apis/ceph.rook.io/v1"
	"github.com/rook/rook/pkg/clusterd"
	cephclient "github.com/rook/rook/pkg/daemon/ceph/client"
	"github.com/rook/rook/pkg/operator/ceph/cluster/osd"
	"github.com/rook/rook/pkg/operator/k8sutil"
	exectest "github.com/rook/rook/pkg/util/exec/test"
	"github.com/stretchr/testify/assert"
	corev1 "k8s.io/api/core/v1"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/types"
	clientgoscheme "k8s.io/client-go/kubernetes/scheme"
	"sigs.k8s.io/controller-runtime/pkg/client"
	"sigs.k8s.io/controller-runtime/pkg/client/fake"
)

const tnfTestNamespace = "rook-ceph"

func outOfServiceNode(name string, effect corev1.TaintEffect) *corev1.Node {
	return &corev1.Node{
		ObjectMeta: metav1.ObjectMeta{Name: name},
		Spec: corev1.NodeSpec{
			Taints: []corev1.Taint{{Key: taintNodeOutOfService, Effect: effect}},
		},
	}
}

// osdPod builds an OSD pod scheduled on the given node and labeled with the given OSD id.
func osdPod(name, nodeName, osdID string) *corev1.Pod {
	return &corev1.Pod{
		ObjectMeta: metav1.ObjectMeta{
			Name:      name,
			Namespace: tnfTestNamespace,
			Labels: map[string]string{
				k8sutil.AppAttr:   osd.AppName,
				osd.OsdIdLabelKey: osdID,
			},
		},
		Spec: corev1.PodSpec{NodeName: nodeName},
	}
}

func TestNodeHasOutOfServiceTaint(t *testing.T) {
	tests := []struct {
		name     string
		node     *corev1.Node
		expected bool
	}{
		{
			name:     "no taints",
			node:     &corev1.Node{},
			expected: false,
		},
		{
			name:     "out-of-service taint with NoExecute effect",
			node:     outOfServiceNode("node1", corev1.TaintEffectNoExecute),
			expected: true,
		},
		{
			name:     "out-of-service taint with wrong effect",
			node:     outOfServiceNode("node1", corev1.TaintEffectNoSchedule),
			expected: false,
		},
		{
			name: "different taint key",
			node: &corev1.Node{Spec: corev1.NodeSpec{Taints: []corev1.Taint{
				{Key: "node.kubernetes.io/unreachable", Effect: corev1.TaintEffectNoExecute},
			}}},
			expected: false,
		},
		{
			name: "out-of-service taint among others",
			node: &corev1.Node{Spec: corev1.NodeSpec{Taints: []corev1.Taint{
				{Key: "node.kubernetes.io/unreachable", Effect: corev1.TaintEffectNoExecute},
				{Key: taintNodeOutOfService, Effect: corev1.TaintEffectNoExecute},
			}}},
			expected: true,
		},
	}

	for _, tt := range tests {
		t.Run(tt.name, func(t *testing.T) {
			assert.Equal(t, tt.expected, nodeHasOutOfServiceTaint(tt.node))
		})
	}
}

func TestReconcileOnOutOfServiceTaint(t *testing.T) {
	assert.True(t, reconcileOnOutOfServiceTaint(outOfServiceNode("node1", corev1.TaintEffectNoExecute)))
	assert.False(t, reconcileOnOutOfServiceTaint(&corev1.Node{}))
	assert.False(t, reconcileOnOutOfServiceTaint(outOfServiceNode("node1", corev1.TaintEffectNoSchedule)))
}

func TestIsTNFCluster(t *testing.T) {
	c := &cluster{Spec: &cephv1.ClusterSpec{}}
	assert.False(t, c.isTNFCluster())

	c.Spec.Mon.FloatingMon.Name = "c"
	assert.True(t, c.isTNFCluster())
}

// osdIDFromDownArgs returns the osd id passed to a `ceph osd down <id>` command.
func osdIDFromDownArgs(args []string) (string, bool) {
	for i, a := range args {
		if a == "down" && i+1 < len(args) {
			return args[i+1], true
		}
	}
	return "", false
}

// downOSDExecutor returns a mock executor that records the osd ids marked down and, when downErr is
// set, fails the `osd down` command.
func downOSDExecutor(downed *[]string, downErr error) *exectest.MockExecutor {
	executor := &exectest.MockExecutor{}
	executor.MockExecuteCommandWithOutput = func(command string, args ...string) (string, error) {
		if id, ok := osdIDFromDownArgs(args); ok {
			*downed = append(*downed, id)
			return "", downErr
		}
		return "", nil
	}
	return executor
}

func newTNFTestCluster(cl client.Client, executor *exectest.MockExecutor, floatingMon string) *cluster {
	return &cluster{
		ClusterInfo: &cephclient.ClusterInfo{
			Context:   context.TODO(),
			Namespace: tnfTestNamespace,
		},
		context: &clusterd.Context{
			Executor: executor,
			Client:   cl,
		},
		Namespace:      tnfTestNamespace,
		namespacedName: types.NamespacedName{Namespace: tnfTestNamespace, Name: tnfTestNamespace},
		Spec: &cephv1.ClusterSpec{
			Mon: cephv1.MonSpec{FloatingMon: cephv1.FloatingMonSpec{Name: floatingMon}},
		},
	}
}

func fakeClientWithObjects(objs ...client.Object) client.Client {
	return fake.NewClientBuilder().WithScheme(clientgoscheme.Scheme).WithObjects(objs...).Build()
}

func TestFenceOutOfServiceNodes(t *testing.T) {
	t.Run("no-op for non-TNF cluster", func(t *testing.T) {
		var downed []string
		executor := downOSDExecutor(&downed, nil)
		cl := fakeClientWithObjects(
			outOfServiceNode("downnode", corev1.TaintEffectNoExecute),
			osdPod("osd-0", "downnode", "0"),
		)
		c := newTNFTestCluster(cl, executor, "")

		assert.NoError(t, c.fenceOutOfServiceNodes())
		assert.Empty(t, downed, "no OSD should be marked down for a non-TNF cluster")
	})

	t.Run("no tainted nodes marks nothing down", func(t *testing.T) {
		var downed []string
		executor := downOSDExecutor(&downed, nil)
		cl := fakeClientWithObjects(
			&corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "healthy"}},
			osdPod("osd-0", "healthy", "0"),
		)
		c := newTNFTestCluster(cl, executor, "c")

		assert.NoError(t, c.fenceOutOfServiceNodes())
		assert.Empty(t, downed)
	})

	t.Run("marks down only OSDs on the tainted node", func(t *testing.T) {
		var downed []string
		executor := downOSDExecutor(&downed, nil)
		cl := fakeClientWithObjects(
			outOfServiceNode("downnode", corev1.TaintEffectNoExecute),
			&corev1.Node{ObjectMeta: metav1.ObjectMeta{Name: "healthy"}},
			osdPod("osd-0", "downnode", "0"),
			osdPod("osd-1", "downnode", "1"),
			osdPod("osd-2", "healthy", "2"),
		)
		c := newTNFTestCluster(cl, executor, "c")

		assert.NoError(t, c.fenceOutOfServiceNodes())
		assert.ElementsMatch(t, []string{"0", "1"}, downed)
	})

	t.Run("marks down a portable OSD by its scheduled node", func(t *testing.T) {
		// A portable OSD's CRUSH host is the PVC name, but its pod is scheduled on the node, so it
		// is still found and fenced.
		var downed []string
		executor := downOSDExecutor(&downed, nil)
		portable := osdPod("osd-5", "downnode", "5")
		portable.Labels[osd.OSDOverPVCLabelKey] = "set1-data-0"
		cl := fakeClientWithObjects(
			outOfServiceNode("downnode", corev1.TaintEffectNoExecute),
			portable,
		)
		c := newTNFTestCluster(cl, executor, "c")

		assert.NoError(t, c.fenceOutOfServiceNodes())
		assert.ElementsMatch(t, []string{"5"}, downed)
	})

	t.Run("skips a pod without an osd id label", func(t *testing.T) {
		var downed []string
		executor := downOSDExecutor(&downed, nil)
		bad := osdPod("osd-bad", "downnode", "")
		delete(bad.Labels, osd.OsdIdLabelKey)
		cl := fakeClientWithObjects(
			outOfServiceNode("downnode", corev1.TaintEffectNoExecute),
			bad,
		)
		c := newTNFTestCluster(cl, executor, "c")

		assert.NoError(t, c.fenceOutOfServiceNodes())
		assert.Empty(t, downed)
	})

	t.Run("returns error when marking an OSD down fails", func(t *testing.T) {
		var downed []string
		executor := downOSDExecutor(&downed, errors.New("boom"))
		cl := fakeClientWithObjects(
			outOfServiceNode("downnode", corev1.TaintEffectNoExecute),
			osdPod("osd-0", "downnode", "0"),
		)
		c := newTNFTestCluster(cl, executor, "c")

		assert.Error(t, c.fenceOutOfServiceNodes())
	})
}
