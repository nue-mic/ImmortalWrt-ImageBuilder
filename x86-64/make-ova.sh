#!/usr/bin/env bash
# make-ova.sh — 将 streamOptimized 子格式的 .vmdk 打包成 ESXi 可直接部署的 .ova
#
# 用法：make-ova.sh <input.vmdk> <bios|efi> <disk_capacity_mb> <output.ova>
#
# 设计要点：
#  1) OVA 本质是一个 tar 归档，顺序必须 .ovf 在前、.vmdk 在后（ESXi 流式解析）
#  2) 不打包 .mf manifest 文件，避开 SHA256 编码/换行雷区（ESXi 接受省略 .mf）
#  3) VirtualSystemType=vmx-13 兼容 ESXi 5.5+ 全系（含 7.0 U2 / 8.0）
#  4) firmware 由参数控制，BIOS / EFI 分别生成两个 .ova
#  5) 不依赖 ovftool 闭源工具，纯 bash + tar 完成

set -euo pipefail

if [ $# -ne 4 ]; then
    echo "Usage: $0 <input.vmdk> <bios|efi> <disk_capacity_mb> <output.ova>" >&2
    exit 1
fi

VMDK="$1"
FIRMWARE="$2"
CAPACITY_MB="$3"
OUT_OVA="$4"

[ -f "$VMDK" ] || { echo "❌ Input vmdk not found: $VMDK" >&2; exit 1; }
case "$FIRMWARE" in
    bios|efi) ;;
    *) echo "❌ Firmware must be 'bios' or 'efi'" >&2; exit 1 ;;
esac
[[ "$CAPACITY_MB" =~ ^[0-9]+$ ]] || { echo "❌ capacity_mb must be a positive integer" >&2; exit 1; }

VMDK_NAME=$(basename "$VMDK")
VMDK_SIZE=$(stat -c '%s' "$VMDK")
BASE_NAME=$(basename "$VMDK" .vmdk)
VM_NAME="$BASE_NAME"

WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

OVF_FILE="$WORK_DIR/${BASE_NAME}.ovf"

cat > "$OVF_FILE" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<Envelope xmlns="http://schemas.dmtf.org/ovf/envelope/1"
          xmlns:cim="http://schemas.dmtf.org/wbem/wscim/1/common"
          xmlns:ovf="http://schemas.dmtf.org/ovf/envelope/1"
          xmlns:rasd="http://schemas.dmtf.org/wbem/wscim/1/cim-schema/2/CIM_ResourceAllocationSettingData"
          xmlns:vssd="http://schemas.dmtf.org/wbem/wscim/1/cim-schema/2/CIM_VirtualSystemSettingData"
          xmlns:vmw="http://www.vmware.com/schema/ovf"
          xmlns:xsi="http://www.w3.org/2001/XMLSchema-instance">
  <References>
    <File ovf:href="${VMDK_NAME}" ovf:id="file1" ovf:size="${VMDK_SIZE}"/>
  </References>
  <DiskSection>
    <Info>Virtual disk information</Info>
    <Disk ovf:capacity="${CAPACITY_MB}"
          ovf:capacityAllocationUnits="byte * 2^20"
          ovf:diskId="vmdisk1"
          ovf:fileRef="file1"
          ovf:format="http://www.vmware.com/interfaces/specifications/vmdk.html#streamOptimized"/>
  </DiskSection>
  <NetworkSection>
    <Info>The list of logical networks</Info>
    <Network ovf:name="VM Network">
      <Description>The VM Network</Description>
    </Network>
  </NetworkSection>
  <VirtualSystem ovf:id="${VM_NAME}">
    <Info>ImmortalWrt for ESXi (${FIRMWARE} firmware)</Info>
    <Name>${VM_NAME}</Name>
    <OperatingSystemSection ovf:id="101" vmw:osType="otherLinux64Guest">
      <Info>The kind of installed guest operating system</Info>
      <Description>Other Linux (64-bit)</Description>
    </OperatingSystemSection>
    <VirtualHardwareSection>
      <Info>Virtual hardware requirements</Info>
      <System>
        <vssd:ElementName>Virtual Hardware Family</vssd:ElementName>
        <vssd:InstanceID>0</vssd:InstanceID>
        <vssd:VirtualSystemIdentifier>${VM_NAME}</vssd:VirtualSystemIdentifier>
        <vssd:VirtualSystemType>vmx-13</vssd:VirtualSystemType>
      </System>
      <Item>
        <rasd:AllocationUnits>hertz * 10^6</rasd:AllocationUnits>
        <rasd:Description>Number of Virtual CPUs</rasd:Description>
        <rasd:ElementName>1 virtual CPU(s)</rasd:ElementName>
        <rasd:InstanceID>1</rasd:InstanceID>
        <rasd:ResourceType>3</rasd:ResourceType>
        <rasd:VirtualQuantity>1</rasd:VirtualQuantity>
      </Item>
      <Item>
        <rasd:AllocationUnits>byte * 2^20</rasd:AllocationUnits>
        <rasd:Description>Memory Size</rasd:Description>
        <rasd:ElementName>512 MB of memory</rasd:ElementName>
        <rasd:InstanceID>2</rasd:InstanceID>
        <rasd:ResourceType>4</rasd:ResourceType>
        <rasd:VirtualQuantity>512</rasd:VirtualQuantity>
      </Item>
      <Item>
        <rasd:Address>0</rasd:Address>
        <rasd:Description>SCSI Controller</rasd:Description>
        <rasd:ElementName>scsiController0</rasd:ElementName>
        <rasd:InstanceID>3</rasd:InstanceID>
        <rasd:ResourceSubType>lsilogic</rasd:ResourceSubType>
        <rasd:ResourceType>6</rasd:ResourceType>
      </Item>
      <Item>
        <rasd:AddressOnParent>0</rasd:AddressOnParent>
        <rasd:ElementName>disk1</rasd:ElementName>
        <rasd:HostResource>ovf:/disk/vmdisk1</rasd:HostResource>
        <rasd:InstanceID>4</rasd:InstanceID>
        <rasd:Parent>3</rasd:Parent>
        <rasd:ResourceType>17</rasd:ResourceType>
      </Item>
      <Item>
        <rasd:AddressOnParent>7</rasd:AddressOnParent>
        <rasd:AutomaticAllocation>true</rasd:AutomaticAllocation>
        <rasd:Connection>VM Network</rasd:Connection>
        <rasd:Description>VmxNet3 ethernet adapter</rasd:Description>
        <rasd:ElementName>ethernet0</rasd:ElementName>
        <rasd:InstanceID>5</rasd:InstanceID>
        <rasd:ResourceSubType>VmxNet3</rasd:ResourceSubType>
        <rasd:ResourceType>10</rasd:ResourceType>
      </Item>
      <vmw:Config ovf:required="false" vmw:key="firmware" vmw:value="${FIRMWARE}"/>
    </VirtualHardwareSection>
  </VirtualSystem>
</Envelope>
EOF

cp "$VMDK" "$WORK_DIR/${VMDK_NAME}"

# tar 顺序至关重要：.ovf 在前、.vmdk 在后（ESXi 流式解析需要先看到 ovf）
tar -cf "$OUT_OVA" -C "$WORK_DIR" "${BASE_NAME}.ovf" "${VMDK_NAME}"

echo "✅ Generated $(basename "$OUT_OVA") (firmware=${FIRMWARE}, disk=${CAPACITY_MB}MB, vmdk_bytes=${VMDK_SIZE})"
ls -lh "$OUT_OVA"
