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

package admissionpolicy

import (
	"context"
	"testing"

	"github.com/stretchr/testify/assert"
	"github.com/stretchr/testify/require"
	admissionregistrationv1 "k8s.io/api/admissionregistration/v1"
	kerrors "k8s.io/apimachinery/pkg/api/errors"
	metav1 "k8s.io/apimachinery/pkg/apis/meta/v1"
	"k8s.io/client-go/kubernetes/fake"
)

const operatorNamespace = "openshift-storage"

func TestParseNamespaces(t *testing.T) {
	tests := map[string][]string{
		"":                       nil,
		" , ":                    nil,
		"openshift-storage":      {"openshift-storage"},
		" a ,, b, ":              {"a", "b"},
		"ns-1,ns-2,ns-1":         {"ns-1", "ns-2", "ns-1"},
		"openshift-storage-ext ": {"openshift-storage-ext"},
	}
	for in, want := range tests {
		assert.Equal(t, want, ParseNamespaces(in), "input %q", in)
	}
}

func TestNormalizeNamespaces(t *testing.T) {
	t.Run("operator namespace is added, sorted and deduplicated", func(t *testing.T) {
		got, err := normalizeNamespaces(operatorNamespace, []string{"openshift-storage-external", operatorNamespace, "b", "b"})
		require.NoError(t, err)
		assert.Equal(t, []string{"b", "openshift-storage", "openshift-storage-external"}, got)
	})

	for name, namespaces := range map[string][]string{
		"uppercase":  {"Openshift-Storage"},
		"whitespace": {"a b"},
		"too long":   {"a123456789012345678901234567890123456789012345678901234567890123"},
		"wildcard":   {"*"},
	} {
		t.Run("rejects "+name, func(t *testing.T) {
			_, err := normalizeNamespaces(operatorNamespace, namespaces)
			assert.Error(t, err)
		})
	}

	t.Run("rejects empty operator namespace", func(t *testing.T) {
		_, err := normalizeNamespaces("", []string{"a"})
		assert.Error(t, err)
	})
}

func getObjects(t *testing.T, client *fake.Clientset) (*admissionregistrationv1.ValidatingAdmissionPolicy, *admissionregistrationv1.ValidatingAdmissionPolicyBinding) {
	t.Helper()
	ctx := context.TODO()
	admission := client.AdmissionregistrationV1()

	policy, err := admission.ValidatingAdmissionPolicies().Get(ctx, PolicyName, metav1.GetOptions{})
	if kerrors.IsNotFound(err) {
		policy = nil
	} else {
		require.NoError(t, err)
	}

	binding, err := admission.ValidatingAdmissionPolicyBindings().Get(ctx, PolicyName, metav1.GetOptions{})
	if kerrors.IsNotFound(err) {
		binding = nil
	} else {
		require.NoError(t, err)
	}

	return policy, binding
}

func TestEnsureAppliesPolicy(t *testing.T) {
	ctx := context.TODO()
	client := fake.NewClientset()

	// An operator restart must re-apply the existing objects without failing.
	for range 2 {
		require.NoError(t, Ensure(ctx, client, operatorNamespace, []string{"openshift-storage-external"}))
	}

	policy, binding := getObjects(t, client)
	require.NotNil(t, policy)
	require.NotNil(t, binding)

	spec := policy.Spec
	assert.Equal(t, admissionregistrationv1.Fail, *spec.FailurePolicy)
	require.Len(t, spec.MatchConstraints.ResourceRules, 1)
	rule := spec.MatchConstraints.ResourceRules[0]
	assert.Equal(t, []string{"ceph.rook.io"}, rule.APIGroups)
	assert.Equal(t, []string{"*"}, rule.APIVersions)
	assert.Equal(t, []string{"*"}, rule.Resources)
	assert.Equal(t, []admissionregistrationv1.OperationType{admissionregistrationv1.Create, admissionregistrationv1.Update}, rule.Operations)
	require.Len(t, spec.Validations, 1)
	assert.Equal(t, "false", spec.Validations[0].Expression)
	assert.Equal(t, metav1.StatusReasonForbidden, *spec.Validations[0].Reason)
	assert.Equal(t, "ceph.rook.io custom resources may only be created in namespaces: openshift-storage, openshift-storage-external.", spec.Validations[0].Message)

	assert.Equal(t, PolicyName, binding.Spec.PolicyName)
	assert.Equal(t, []admissionregistrationv1.ValidationAction{admissionregistrationv1.Deny}, binding.Spec.ValidationActions)
	require.Len(t, binding.Spec.MatchResources.NamespaceSelector.MatchExpressions, 1)
	expr := binding.Spec.MatchResources.NamespaceSelector.MatchExpressions[0]
	assert.Equal(t, "kubernetes.io/metadata.name", expr.Key)
	assert.Equal(t, metav1.LabelSelectorOpNotIn, expr.Operator)
	assert.Equal(t, []string{"openshift-storage", "openshift-storage-external"}, expr.Values)
}

func TestEnsureUpdatesNamespaces(t *testing.T) {
	ctx := context.TODO()
	client := fake.NewClientset()

	require.NoError(t, Ensure(ctx, client, operatorNamespace, []string{"openshift-storage-external"}))
	require.NoError(t, Ensure(ctx, client, operatorNamespace, []string{"other"}))

	_, binding := getObjects(t, client)
	require.NotNil(t, binding)
	assert.Equal(t, []string{"openshift-storage", "other"}, binding.Spec.MatchResources.NamespaceSelector.MatchExpressions[0].Values)
}

func TestEnsureRemovesPolicyWhenUnset(t *testing.T) {
	ctx := context.TODO()
	client := fake.NewClientset()

	require.NoError(t, Ensure(ctx, client, operatorNamespace, []string{"openshift-storage-external"}))
	policy, binding := getObjects(t, client)
	require.NotNil(t, policy)
	require.NotNil(t, binding)

	// Removal must also succeed when the objects are already gone.
	for range 2 {
		require.NoError(t, Ensure(ctx, client, operatorNamespace, nil))
		policy, binding = getObjects(t, client)
		assert.Nil(t, policy)
		assert.Nil(t, binding)
	}
}

func TestEnsureInvalidNamespace(t *testing.T) {
	client := fake.NewClientset()

	assert.Error(t, Ensure(context.TODO(), client, operatorNamespace, []string{"Not_Valid"}))
	policy, binding := getObjects(t, client)
	assert.Nil(t, policy)
	assert.Nil(t, binding)
}
