#!/usr/bin/env bash
# Deploys a headless Windows Server VM to bridge ReFS NVMe partitions

VM_NAME="winservere"
ISO_PATH="/mnt2/Iso/winserver23h2.iso"
REFS_NVME="/dev/nvme1n1p3" # The raw block device containing the ReFS partition

# Clean up existing VM if it exists (for reproducibility)
if virsh dominfo $VM_NAME > /dev/null 2>&1; then
    echo "Destroying existing $VM_NAME..."
    virsh destroy $VM_NAME
    virsh undefine $VM_NAME --remove-all-storage
fi

echo "Provisioning $VM_NAME on ZFS..."

virt-install \
  --name $VM_NAME \
  --memory 4096 \
  --vcpus 4 \
  --os-variant win2k22 \
  --disk path=$ISO_PATH,device=cdrom \
  --disk path=$REFS_NVME,bus=sata \
  --disk pool=zfs-pool,size=30,bus=virtio \
  --graphics vnc,listen=0.0.0.0 \
  --network default,model=virtio \
  --noautoconsole

echo "Deployment initiated. Connect via VNC to complete Windows setup."
