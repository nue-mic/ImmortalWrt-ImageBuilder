#!/usr/bin/env bash
# make-ova.sh — 将 streamOptimized 子格式的 .vmdk 打包成 ESXi 7+ 可直接部署的 .ova
#
# 用法：make-ova.sh <input.vmdk> <bios|efi> <output.ova>
#
# 工程要点（每条都对应实测踩过的坑）：
#   1) tar 必须 .ovf 排第一、.vmdk 在后；--format=ustar -b 1 + 删 PAX 头，
#      防 ESXi NFC 解析时多余 padding/扩展头让 vmdk 起始偏移错位
#   2) OVF 强制 UTF-8 无 BOM（cat heredoc + LC_ALL=C.UTF-8 已保证）
#   3) <Disk ovf:capacity> 从 vmdk virtual-size 自动算，+1 MB 安全余量，
#      避免 "postNFCData failed: Capacity of uploaded disk is larger than requested"
#   4) <File ovf:size> = vmdk 实际字节数，差 1 字节都拒
#   5) ovf:populatedSize 单位 = byte（不管 capacityAllocationUnits 是什么）
#   6) VirtualSystemType=vmx-17（ESXi 7.0 默认，Photon 模板用 vmx-14/17）
#   7) OperatingSystemSection ovf:id=36（Linux），osType=other5xLinux64Guest
#      不识别时 ESXi 自动回退 otherLinux64Guest，零风险
#   8) Disk format URL 必须精确 "streamOptimized"（小 s 大 O 大小写敏感）
#   9) SCSI 控制器用 lsilogic，与 qemu-img -o adapter_type=lsilogic 同步
#  10) VmxNet3 网卡（OpenWrt 内核已带 vmxnet3 模块）
#  11) <vmw:Config> 必须是 VirtualHardwareSection 的直接子元素 + ovf:required="false"
#  12) EFI 模式显式 efiSecureBootEnabled=false，防 7.0 U2 默认开启 SecureBoot 拒签未签名内核
#  13) 不放 .mf manifest，避开 SHA256 编码/行尾雷区（ESXi 接受省略）

set -euo pipefail
export LANG=C.UTF-8 LC_ALL=C.UTF-8

if [ $# -ne 3 ]; then
    echo "Usage: $0 <input.vmdk> <bios|efi> <output.ova>" >&2
    exit 1
fi

VMDK="$1"
FIRMWARE="$2"
OUT_OVA="$3"

[ -f "$VMDK" ] || { echo "❌ Input vmdk not found: $VMDK" >&2; exit 1; }
case "$FIRMWARE" in
    bios|efi) ;;
    *) echo "❌ Firmware must be 'bios' or 'efi'" >&2; exit 1 ;;
esac
command -v qemu-img >/dev/null 2>&1 || { echo "❌ qemu-img not found (apt-get install qemu-utils)" >&2; exit 1; }
command -v jq        >/dev/null 2>&1 || { echo "❌ jq not found (apt-get install jq)" >&2; exit 1; }
command -v tar       >/dev/null 2>&1 || { echo "❌ tar not found" >&2; exit 1; }

VMDK_NAME=$(basename "$VMDK")
VMDK_SIZE=$(stat -c '%s' "$VMDK")
BASE_NAME=$(basename "$VMDK" .vmdk)
VM_NAME="$BASE_NAME"

# ============ 1. 读取 vmdk 真实容量与格式 ============
QEMU_JSON=$(qemu-img info --output=json "$VMDK")

VIRTUAL_BYTES=$(echo "$QEMU_JSON" | jq -r '."virtual-size"')
[[ "$VIRTUAL_BYTES" =~ ^[0-9]+$ ]] || { echo "❌ Failed to read vmdk virtual-size from qemu-img" >&2; exit 1; }

VMDK_FORMAT=$(echo "$QEMU_JSON" | jq -r '."format-specific".data."create-type" // "unknown"')
echo "▶ vmdk subformat detected: ${VMDK_FORMAT}"
if [ "$VMDK_FORMAT" != "streamOptimized" ]; then
    echo "❌ vmdk 不是 streamOptimized 子格式（实际：${VMDK_FORMAT}）" >&2
    echo "   ESXi 部署 OVA 时会拒绝。请用 qemu-img convert -O vmdk -o subformat=streamOptimized,adapter_type=lsilogic 重新转换" >&2
    exit 1
fi

# OVF capacity = virtual-size 向上取整到 MB，再 +1 MB 安全余量
# ESXi 检查规则：OVF.capacity >= vmdk.virtual-size；多 1 MB 不影响 thin 分配
CAPACITY_MB=$(( (VIRTUAL_BYTES + 1048575) / 1048576 + 1 ))
# populatedSize 单位 = byte（OVF 1.1 spec DSP0243 §9.1）；等于 virtual-size
POPULATED_BYTES=$VIRTUAL_BYTES
echo "▶ vmdk virtual-size = ${VIRTUAL_BYTES} bytes → OVF capacity = ${CAPACITY_MB} MB"

# ============ 2. 渲染 OVF XML ============
WORK_DIR=$(mktemp -d)
trap 'rm -rf "$WORK_DIR"' EXIT

OVF_FILE="$WORK_DIR/${BASE_NAME}.ovf"

# EFI 模式时附加 SecureBoot 显式关闭项（防 ESXi 7.0 U2 默认开启拒签未签名 GRUB）
FIRMWARE_CONFIG="      <vmw:Config ovf:required=\"false\" vmw:key=\"firmware\" vmw:value=\"${FIRMWARE}\"/>"
if [ "$FIRMWARE" = "efi" ]; then
    FIRMWARE_CONFIG="${FIRMWARE_CONFIG}
      <vmw:Config ovf:required=\"false\" vmw:key=\"bootOptions.efiSecureBootEnabled\" vmw:value=\"false\"/>"
fi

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
          ovf:format="http://www.vmware.com/interfaces/specifications/vmdk.html#streamOptimized"
          ovf:populatedSize="${POPULATED_BYTES}"/>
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
    <OperatingSystemSection ovf:id="36" vmw:osType="other5xLinux64Guest">
      <Info>The kind of installed guest operating system</Info>
      <Description>Other 5.x or later Linux (64-bit)</Description>
    </OperatingSystemSection>
    <VirtualHardwareSection>
      <Info>Virtual hardware requirements</Info>
      <System>
        <vssd:ElementName>Virtual Hardware Family</vssd:ElementName>
        <vssd:InstanceID>0</vssd:InstanceID>
        <vssd:VirtualSystemIdentifier>${VM_NAME}</vssd:VirtualSystemIdentifier>
        <vssd:VirtualSystemType>vmx-17</vssd:VirtualSystemType>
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
${FIRMWARE_CONFIG}
    </VirtualHardwareSection>
  </VirtualSystem>
</Envelope>
EOF

# 防御性校验：OVF 不能带 BOM（部分 ESXi XML parser 会拒绝）
if head -c 3 "$OVF_FILE" | od -An -tx1 | tr -d ' \n' | grep -qi "^efbbbf$"; then
    echo "❌ OVF 包含 UTF-8 BOM，ESXi XML parser 会拒绝" >&2
    exit 1
fi

cp "$VMDK" "$WORK_DIR/${VMDK_NAME}"

# ============ 3. tar 打包成 OVA ============
# --format=ustar：POSIX ustar 1988 — 没有 PaxHeader / 扩展头，ESXi 干净解析
# -b 1：block factor = 512B（默认 20 会把整个归档填充到 10KB 倍数，多余 padding 可能让 NFC 解析错位）
# --owner / --group=0：跨平台一致，归档里不带本地 uid/gid
# 文件顺序：.ovf 必须第一个（ESXi 流式解析强制要求）
# 注：ustar 不支持 --pax-option（PaxHeader 是 pax 格式专有）；ustar 本身就不写扩展头，无需删
tar --format=ustar \
    --owner=0 --group=0 \
    -b 1 \
    -cf "$OUT_OVA" \
    -C "$WORK_DIR" \
    "${BASE_NAME}.ovf" \
    "${VMDK_NAME}"

echo "✅ Generated $(basename "$OUT_OVA") (firmware=${FIRMWARE}, capacity=${CAPACITY_MB}MB, vmdk_bytes=${VMDK_SIZE})"
ls -lh "$OUT_OVA"
