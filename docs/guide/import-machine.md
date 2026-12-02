# Move a machine from another app

Copy a Windows, Linux, or macOS machine from another app into OSMates, which leaves the original as it is.

## Before you start

- Windows and Linux machines must be for Arm. OSMates refuses x86_64 disks.
- Shut the machine down in its original app. OSMates [can't always tell](known-issues.md#import-doesnt-detect-a-running-machine) that it's running.
- Merge disk snapshot layers in the original app.

## Import a machine

1. Choose **File > Open** and select the machine's folder or disk, or drag it to the library.
2. Review what comes across and what stays behind.
3. Click **Import**, then start the machine.

CPUs and memory come from the original machine, within what your Mac has. The disk keeps its size.

`--check` reads the source without importing it:

```sh
osmates vm import --check ~/Machines/Windows-11
osmates vm import ~/Machines/Windows-11 --name win11
```

The [`vm import` reference](https://osmates.com/docs/cli/vm/import) lists the other options.

## Move Windows from another app

OSMates reads VMDK disks with a VMX file, `.hdd` folders, and bundles with a `config.plist` and qcow2 or RAW disks. Prepare Windows first, or install the guest agent by hand after the first start.

### Prepare Windows

1. In the original app, start Windows and uninstall that app's tools.
2. In OSMates, choose **File > New Machine**, select **From Another App**, then click **Save Preparation Disc**.
3. Attach the disc in the original app. In Windows, open the **OSMATES** drive and run **Prepare for OSMates**.
4. Note the system UUID it prints, and let Windows shut down.

Preparation installs the guest agent, turns hibernation off, and suspends BitLocker for one start. `osmates vm import --preparation-disc ~/Desktop/OSMates.iso` saves the disc too, over any file of that name.

### Import Windows

[Import the machine](#import-a-machine). For a `.hdd` folder, paste the system UUID. To have OSMates sign in for you, enter the account password before you click **Import**, or pipe it in:

```sh
printf '%s\n' "$PASSWORD" | osmates vm import ~/Machines/Windows-11 --password-stdin
```

A library holds one machine per system UUID. `--new-identity` gives Windows a new PC identity. You may need to activate Windows again, because its hardware changed.

Without preparation, the OSMATES disc appears at each start until the guest agent answers. Sign in, open the disc, and run **Install OSMates**. If Smart App Control blocks it, see [Allow the Windows guest agent](windows-guest-agent.md).

### Recover access after a Windows import

The old TPM stays behind, with Windows Hello, passkeys, and work or school keys. So do firmware settings, snapshots, saved states, and other disks. Set up Windows Hello again, online for a Microsoft account. An account that signs in only with Windows Hello needs a password before you import.

Without preparation, Windows can stop at BitLocker recovery. Find the 48-digit key at [aka.ms/myrecoverykey](https://aka.ms/myrecoverykey). Decrypt a disk the original app encrypts there first.

An unprepared machine that used SATA can stop with `0x7B`. Prepare it in the original app and import it again.

## Move Linux from another app

OSMates reads the Windows sources, plus ASIF disks in bundles and a single RAW, qcow2, or VMDK disk.

### Prepare Linux

1. Check that the disk has `\EFI\BOOT\BOOTAA64.EFI`. For an older Debian or a custom install, run `sudo grub-install --force-extra-removable` in the machine.
2. If the initramfs only fits the old hardware, rebuild it with virtio. On Fedora, run `sudo dracut -f --regenerate-all --no-hostonly`.
3. [Save the preparation disc](#prepare-windows) and attach it in the original app.
4. In the machine, install the guest agent as root. Accounts stay as they are.

   ```sh
   d=$(findfs LABEL=OSMATES) && mount -o ro "$d" /mnt && sh /mnt/osmates-install
   umount /mnt
   ```

5. Shut the machine down.

### Import Linux

`--user` names the account OSMates uses. Without it, OSMates takes the first account that signs in to the desktop.

```sh
osmates vm import ~/Machines/Debian --user alex
osmates vm start debian --wait agent
```

SATA, SCSI, and IDE disks become virtio disks, and NVMe stays NVMe. The MAC address stays unless another machine uses it, and `--new-identity` gives a new one. Other disks come along, unless you add `--without-other-disks`.

If the machine has no network, see [Imported Linux machine has no network](known-issues.md#imported-linux-machine-has-no-network). For a fresh machine with cloud-init instead, click **Use as Disk Image** in the import form.

## Move macOS from another app

OSMates imports a macOS machine that another app runs on Apple Virtualization. Its folder holds `HardwareModel`, `MachineIdentifier`, `AuxiliaryStorage`, and `Disk.img`, or a `config.plist` for Apple's backend. OSMates checks that your Mac supports its hardware model first.

1. In the original app, resume the machine if it's suspended, then shut it down.
2. In OSMates, choose **File > Open** and select its folder.
3. Start the machine and sign in.
4. Open **My Shared Files** and install **OSMates Agent.pkg**. For macOS 12, see [Install an older macOS](macos.md#install-an-older-macos).

The password is optional, for `osmates vm sign-in`:

```sh
printf '%s\n' "$PASSWORD" | osmates vm import ~/Machines/VM.bundle --password-stdin --user alex
```

The machine keeps its identifier, so don't run another copy of it at the same time. The second copy to start gets a new identity, and you sign in to iCloud again.
