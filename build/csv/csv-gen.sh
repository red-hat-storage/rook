#!/usr/bin/env bash
set -e

set -x
getconf ARG_MAX

source "../../build/common.sh"

#############
# VARIABLES #
#############

operator_sdk="${OPERATOR_SDK:-operator-sdk}"
yq="${YQv3:-yq}"
PLATFORM=$(go env GOARCH)

YQ_CMD_DELETE=("$yq" delete -i)
YQ_CMD_MERGE_OVERWRITE=("$yq" merge --inplace --overwrite --prettyPrint)
YQ_CMD_MERGE=("$yq" merge --arrays=append --inplace)
YQ_CMD_WRITE=("$yq" write --inplace -P)
CSV_FILE_NAME="../../build/csv/ceph/$PLATFORM/manifests/rook-ceph-operator.clusterserviceversion.yaml"
EXTERNAL_CLUSTER_SCRIPT_CONFIGMAP="../../build/csv/ceph/$PLATFORM/manifests/rook-ceph-external-cluster-script-config_v1_configmap.yaml"
CEPH_EXTERNAL_SCRIPT_FILE="../../deploy/examples/create-external-cluster-resources.py"
ASSEMBLE_FILE_COMMON="../../deploy/olm/assemble/metadata-common.yaml"
ASSEMBLE_FILE_OCP="../../deploy/olm/assemble/metadata-ocp.yaml"

LATEST_ROOK_CSI_CEPH_IMAGE="quay.io/cephcsi/cephcsi:v3.10.2"
LATEST_ROOK_CSI_REGISTRAR_IMAGE="registry.k8s.io/sig-storage/csi-node-driver-registrar:v2.10.0"
LATEST_ROOK_CSI_RESIZER_IMAGE="registry.k8s.io/sig-storage/csi-resizer:v1.10.0"
LATEST_ROOK_CSI_PROVISIONER_IMAGE="registry.k8s.io/sig-storage/csi-provisioner:v4.0.0"
LATEST_ROOK_CSI_SNAPSHOTTER_IMAGE="registry.k8s.io/sig-storage/csi-snapshotter:v7.0.1"
LATEST_ROOK_CSI_ATTACHER_IMAGE="registry.k8s.io/sig-storage/csi-attacher:v4.5.0"
LATEST_ROOK_CSIADDONS_IMAGE="quay.io/csiaddons/k8s-sidecar:v0.8.0"

ROOK_CSI_CEPH_IMAGE=${ROOK_CSI_CEPH_IMAGE:-${LATEST_ROOK_CSI_CEPH_IMAGE}}
ROOK_CSI_REGISTRAR_IMAGE=${ROOK_CSI_REGISTRAR_IMAGE:-${LATEST_ROOK_CSI_REGISTRAR_IMAGE}}
ROOK_CSI_RESIZER_IMAGE=${ROOK_CSI_RESIZER_IMAGE:-${LATEST_ROOK_CSI_RESIZER_IMAGE}}
ROOK_CSI_PROVISIONER_IMAGE=${ROOK_CSI_PROVISIONER_IMAGE:-${LATEST_ROOK_CSI_PROVISIONER_IMAGE}}
ROOK_CSI_SNAPSHOTTER_IMAGE=${ROOK_CSI_SNAPSHOTTER_IMAGE:-${LATEST_ROOK_CSI_SNAPSHOTTER_IMAGE}}
ROOK_CSI_ATTACHER_IMAGE=${ROOK_CSI_ATTACHER_IMAGE:-${LATEST_ROOK_CSI_ATTACHER_IMAGE}}
ROOK_CSIADDONS_IMAGE=${ROOK_CSIADDONS_IMAGE:-${LATEST_ROOK_CSIADDONS_IMAGE}}
# Namespaces in which ceph.rook.io CRs may be created. The operator enforces this with a
# ValidatingAdmissionPolicy; set this to an empty string to generate a CSV without the policy.
ROOK_CEPH_CRS_ALLOWED_NAMESPACES=${ROOK_CEPH_CRS_ALLOWED_NAMESPACES-"openshift-storage,openshift-storage-external"}

#############
# FUNCTIONS #
#############

function generate_csv() {
    kubectl kustomize ../../deploy/examples/ | "$operator_sdk" generate bundle --package="rook-ceph-operator" --output-dir="../../build/csv/ceph/$PLATFORM" --extra-service-accounts=rook-ceph-default,rook-csi-rbd-provisioner-sa,rook-csi-rbd-plugin-sa,rook-csi-cephfs-provisioner-sa,rook-csi-nfs-provisioner-sa,rook-csi-nfs-plugin-sa,rook-csi-cephfs-plugin-sa,rook-ceph-system,rook-ceph-rgw,rook-ceph-purge-osd,rook-ceph-osd,rook-ceph-mgr,rook-ceph-cmd-reporter

    # cleanup to get the expected state before merging the real data from assembles
    "${YQ_CMD_DELETE[@]}" "$CSV_FILE_NAME" 'spec.icon[*]'
    "${YQ_CMD_DELETE[@]}" "$CSV_FILE_NAME" 'spec.installModes[*]'
    "${YQ_CMD_DELETE[@]}" "$CSV_FILE_NAME" 'spec.keywords[0]'
    "${YQ_CMD_DELETE[@]}" "$CSV_FILE_NAME" 'spec.maintainers[0]'

    # Update the "create-external-resources.py" script value in annotation and configmap
    # In CI: `/home/runner/work/rook/rook/.cache/tools/linux_amd64/yq-3.4.1: Argument list too long`
    # The kernel has run out of stack space for the shell commands somehow.
    # Use a multi-stage flow using a temp file to avoid sending full base64 script as an argument.
    base64 <$CEPH_EXTERNAL_SCRIPT_FILE > /tmp/script64 # base64 encode script into temp file

    # set up temp file for annotation
    cp /tmp/script64 /tmp/annotation64
    # indent the temp file's script 6 spaces
    sed -i 's/^/      /' /tmp/annotation64
    # prepend metadata.annotations.externalClusterScript to turn it into a valid yaml definition of annotation
    sed -i '1i\
metadata:\
  annotations:\
    externalClusterScript: |-' /tmp/annotation64

    "${YQ_CMD_MERGE_OVERWRITE[@]}" "$CSV_FILE_NAME" "$ASSEMBLE_FILE_COMMON"
    # merge the tempfile's metadata.annotations.externalClusterScript onto the CSV to update it
    "$yq" merge --inplace --overwrite -P "$CSV_FILE_NAME" /tmp/annotation64
    "${YQ_CMD_WRITE[@]}" "$CSV_FILE_NAME" metadata.name "rook-ceph-operator.v${CSV_VERSION}"

    if [[ -n $SKIP_RANGE ]]; then
        "${YQ_CMD_WRITE[@]}" "$CSV_FILE_NAME" metadata.annotations.[olm.skipRange] "${SKIP_RANGE}"
    fi

    if [[ -n $REPLACES_CSV_VERSION ]]; then
        "${YQ_CMD_WRITE[@]}" "$CSV_FILE_NAME" spec.replaces "${REPLACES_CSV_VERSION}"
    fi

    "${YQ_CMD_MERGE[@]}" "$CSV_FILE_NAME" "$ASSEMBLE_FILE_OCP"

    # We don't need to include these files in csv as ocs-operator creates its own.
    rm -rf "../../build/csv/ceph/$PLATFORM/manifests/rook-ceph-operator-config_v1_configmap.yaml"

    # set up temp file for configmap
    cp /tmp/script64 /tmp/configmap64
    # indent the temp file's script 4 spaces
    sed -i 's/^/    /' /tmp/configmap64
    # prepend data.script to turn it into a valid yaml definition of configmap data
    sed -i '1i\
data:\
  script: |-' /tmp/configmap64
    # merge the tempfile's data.script onto the CSV to update it
    "$yq" merge --inplace --overwrite -P "$EXTERNAL_CLUSTER_SCRIPT_CONFIGMAP" /tmp/configmap64

    # This change are just to make the CSV file as it was earlier and as ocs-operator reads.
    # Skipping this change for darwin since `sed -i` doesn't work with darwin properly.
    # and the csv is not ever needed in the mac builds.
    if [[ "$OSTYPE" == "darwin"* ]]; then
        return
    fi

    sed -i "s|containerImage: .*/rook/ceph:.*|containerImage: $ROOK_IMAGE|" "$CSV_FILE_NAME"
    sed -i "s|image: .*/rook/ceph:.*|image: $ROOK_IMAGE|" "$CSV_FILE_NAME"
    sed -i "s/name: rook-ceph.v.*/name: rook-ceph-operator.v$CSV_VERSION/g" "$CSV_FILE_NAME"
    sed -i "s/version: 0.0.0/version: $CSV_VERSION/g" "$CSV_FILE_NAME"

    # Update the csi version according to the downstream build env change
    sed -i "s|$LATEST_ROOK_CSI_CEPH_IMAGE|$ROOK_CSI_CEPH_IMAGE|g" "$CSV_FILE_NAME"
    sed -i "s|$LATEST_ROOK_CSI_REGISTRAR_IMAGE|$ROOK_CSI_REGISTRAR_IMAGE|g" "$CSV_FILE_NAME"
    sed -i "s|$LATEST_ROOK_CSI_RESIZER_IMAGE|$ROOK_CSI_RESIZER_IMAGE|g" "$CSV_FILE_NAME"
    sed -i "s|$LATEST_ROOK_CSI_PROVISIONER_IMAGE|$ROOK_CSI_PROVISIONER_IMAGE|g" "$CSV_FILE_NAME"
    sed -i "s|$LATEST_ROOK_CSI_SNAPSHOTTER_IMAGE|$ROOK_CSI_SNAPSHOTTER_IMAGE|g" "$CSV_FILE_NAME"
    sed -i "s|$LATEST_ROOK_CSI_ATTACHER_IMAGE|$ROOK_CSI_ATTACHER_IMAGE|g" "$CSV_FILE_NAME"
    sed -i "s|$LATEST_ROOK_CSIADDONS_IMAGE|$ROOK_CSIADDONS_IMAGE|g" "$CSV_FILE_NAME"

    # The rook-ceph-operator deployment in the generated CSV must set the
    # ROOK_CEPH_CRS_ALLOWED_NAMESPACES env var so the operator applies the
    # ValidatingAdmissionPolicy. This branch's csv-gen.sh uses yq v3, which cannot
    # inject it here; add it manually to the generated CSV instead. See the committed
    # build/csv/ceph/rook-ceph-operator.clusterserviceversion.yaml for the expected value.
    if [[ -n "$ROOK_CEPH_CRS_ALLOWED_NAMESPACES" ]]; then
        echo "ERROR: manually add env var ROOK_CEPH_CRS_ALLOWED_NAMESPACES=\"$ROOK_CEPH_CRS_ALLOWED_NAMESPACES\" to the rook-ceph-operator container in $CSV_FILE_NAME (yq v3 cannot inject it on this branch)" >&2
        exit 1
    fi

    mv "../../build/csv/ceph/$PLATFORM/manifests/"* "../../build/csv/ceph/"
    rm -rf "../../build/csv/ceph/$PLATFORM"
}

if [ "$PLATFORM" == "amd64" ]; then
    generate_csv
fi
