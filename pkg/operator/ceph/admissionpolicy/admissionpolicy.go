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

// Package admissionpolicy manages the ValidatingAdmissionPolicy that restricts the namespaces in
// which ceph.rook.io custom resources may be created or updated.
package admissionpolicy

import (
	"context"
	"fmt"
	"slices"
	"strings"

	"github.com/coreos/pkg/capnslog"
	"github.com/pkg/errors"
	cephv1 "github.com/rook/rook/pkg/apis/ceph.rook.io/v1"
	admissionregistrationv1 "k8s.io/api/admissionregistration/v1"
	kerrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/apimachinery/pkg/util/validation"
	admissionregistrationv1ac "k8s.io/client-go/applyconfigurations/admissionregistration/v1"
	metav1ac "k8s.io/client-go/applyconfigurations/meta/v1"
	"k8s.io/client-go/kubernetes"
)

const (
	// AllowedNamespacesEnvVar holds a comma separated list of namespaces in which ceph.rook.io
	// custom resources may be created or updated. When it is set, the operator applies a
	// ValidatingAdmissionPolicy denying CREATE/UPDATE of ceph.rook.io resources in every other
	// namespace. When it is unset or empty, the policy is removed.
	AllowedNamespacesEnvVar = "ROOK_CEPH_CRS_ALLOWED_NAMESPACES"

	// PolicyName is the name of both the ValidatingAdmissionPolicy and its binding. The operator
	// RBAC is restricted to this name, so it must not change without updating the ClusterRole.
	PolicyName = "restrict-rook-ceph-crs-to-storage-namespaces"

	fieldManager       = "rook-ceph-operator"
	namespaceNameLabel = "kubernetes.io/metadata.name"
)

var logger = capnslog.NewPackageLogger("github.com/rook/rook", "op-admission-policy")

// ParseNamespaces splits a comma separated list of namespaces, trimming whitespace and dropping
// empty entries.
func ParseNamespaces(val string) []string {
	var namespaces []string
	for ns := range strings.SplitSeq(val, ",") {
		if ns = strings.TrimSpace(ns); ns != "" {
			namespaces = append(namespaces, ns)
		}
	}
	return namespaces
}

// Ensure applies the ValidatingAdmissionPolicy and its binding so that ceph.rook.io custom
// resources may only be created or updated in allowedNamespaces and in the operator namespace.
// The operator namespace is always allowed so that the operator can never lock out its own CRs.
// When allowedNamespaces is empty, the policy and binding are deleted.
func Ensure(ctx context.Context, clientset kubernetes.Interface, operatorNamespace string, allowedNamespaces []string) error {
	if len(allowedNamespaces) == 0 {
		logger.Infof("%q is not set, removing ValidatingAdmissionPolicy %q if present", AllowedNamespacesEnvVar, PolicyName)
		return remove(ctx, clientset)
	}

	namespaces, err := normalizeNamespaces(operatorNamespace, allowedNamespaces)
	if err != nil {
		return err
	}

	admission := clientset.AdmissionregistrationV1()
	opts := metav1.ApplyOptions{FieldManager: fieldManager, Force: true}

	// Apply the policy before the binding. A binding that refers to a missing policy is ignored.
	if _, err := admission.ValidatingAdmissionPolicies().Apply(ctx, buildPolicy(namespaces), opts); err != nil {
		return errors.Wrapf(err, "failed to apply ValidatingAdmissionPolicy %q", PolicyName)
	}
	if _, err := admission.ValidatingAdmissionPolicyBindings().Apply(ctx, buildPolicyBinding(namespaces), opts); err != nil {
		return errors.Wrapf(err, "failed to apply ValidatingAdmissionPolicyBinding %q", PolicyName)
	}

	logger.Infof("applied ValidatingAdmissionPolicy %q, ceph.rook.io custom resources are restricted to namespaces %v", PolicyName, namespaces)
	return nil
}

func remove(ctx context.Context, clientset kubernetes.Interface) error {
	admission := clientset.AdmissionregistrationV1()

	// Delete the binding first so that the policy is never left half-enforced.
	err := admission.ValidatingAdmissionPolicyBindings().Delete(ctx, PolicyName, metav1.DeleteOptions{})
	if err != nil && !kerrors.IsNotFound(err) {
		return errors.Wrapf(err, "failed to delete ValidatingAdmissionPolicyBinding %q", PolicyName)
	}

	err = admission.ValidatingAdmissionPolicies().Delete(ctx, PolicyName, metav1.DeleteOptions{})
	if err != nil && !kerrors.IsNotFound(err) {
		return errors.Wrapf(err, "failed to delete ValidatingAdmissionPolicy %q", PolicyName)
	}

	return nil
}

// normalizeNamespaces validates the namespaces, adds the operator namespace, and returns them
// sorted and deduplicated so that repeated applies produce an identical object.
func normalizeNamespaces(operatorNamespace string, allowedNamespaces []string) ([]string, error) {
	namespaces := append([]string{operatorNamespace}, allowedNamespaces...)
	for _, ns := range namespaces {
		if errs := validation.IsDNS1123Label(ns); len(errs) > 0 {
			return nil, errors.Errorf("invalid namespace %q in %q: %s", ns, AllowedNamespacesEnvVar, strings.Join(errs, "; "))
		}
	}
	slices.Sort(namespaces)
	return slices.Compact(namespaces), nil
}

func buildPolicy(namespaces []string) *admissionregistrationv1ac.ValidatingAdmissionPolicyApplyConfiguration {
	return admissionregistrationv1ac.ValidatingAdmissionPolicy(PolicyName).
		WithSpec(
			admissionregistrationv1ac.ValidatingAdmissionPolicySpec().
				// Fail closed: if the policy cannot be evaluated, deny the request.
				WithFailurePolicy(admissionregistrationv1.Fail).
				WithMatchConstraints(
					admissionregistrationv1ac.MatchResources().
						WithResourceRules(
							admissionregistrationv1ac.NamedRuleWithOperations().
								WithAPIGroups(cephv1.CustomResourceGroup).
								WithAPIVersions("*").
								WithOperations(admissionregistrationv1.Create, admissionregistrationv1.Update).
								// "*" matches the main resources but not their subresources, so status
								// updates by the operator are unaffected.
								WithResources("*"),
						),
				).
				WithValidations(
					admissionregistrationv1ac.Validation().
						// The binding only matches disallowed namespaces, so this always denies there.
						WithExpression("false").
						WithReason(metav1.StatusReasonForbidden).
						WithMessage(fmt.Sprintf("%s custom resources may only be created in namespaces: %s.",
							cephv1.CustomResourceGroup, strings.Join(namespaces, ", "))),
				),
		)
}

func buildPolicyBinding(namespaces []string) *admissionregistrationv1ac.ValidatingAdmissionPolicyBindingApplyConfiguration {
	return admissionregistrationv1ac.ValidatingAdmissionPolicyBinding(PolicyName).
		WithSpec(
			admissionregistrationv1ac.ValidatingAdmissionPolicyBindingSpec().
				WithPolicyName(PolicyName).
				WithValidationActions(admissionregistrationv1.Deny).
				WithMatchResources(
					admissionregistrationv1ac.MatchResources().
						WithNamespaceSelector(
							metav1ac.LabelSelector().
								WithMatchExpressions(
									metav1ac.LabelSelectorRequirement().
										WithKey(namespaceNameLabel).
										WithOperator(metav1.LabelSelectorOpNotIn).
										WithValues(namespaces...),
								),
						),
				),
		)
}
