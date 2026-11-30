# Reference the boot ISO from the managed VM

Status: Accepted

A configured boot ISO is a caller-owned file. Kitchen records its canonical path before import and asks UTM to attach it as removable media before starting the QEMU VM. The ISO stays at its original path and the box’s existing drives remain attached.

An Apple Events failure can occur after UTM saves a drive. On retry, Kitchen reuses the one removable drive on the managed VM whose source matches the recorded path. Multiple matching drives require manual correction before Kitchen can start the VM. Destroy removes the VM and preserves the ISO.
