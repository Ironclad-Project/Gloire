#!/bin/sh

set -e

script_dir="$(dirname "$0")"
test -z "${script_dir}" && script_dir=.

source_dir="$(cd "${script_dir}"/.. && pwd -P)"
build_dir="$(pwd -P)"

# mkfs.ext2 is in sbin, which not every distro puts in the PATH of users.
PATH="${PATH}:/usr/sbin:/sbin"

# Run a command as root of a user namespace that maps root to the user who
# builds, where the files of that user are root's, as they have to be in the
# image, and with root's usual umask.
as_root() {
    ( umask 022 && exec unshare --user --map-root-user -- "$@" )
}

# Set ARCH based on the build directory.
case "$(basename "${build_dir}")" in
    build-x86_64) ARCH=x86_64 ;;
    build-riscv64) ARCH=riscv64 ;;
    *)
        echo "error: The build directory must be called 'build-<architecture>'." 1>&2
        exit 1
        ;;
esac

# If already initialized, get ARCH from .jinx-parameters file.
if [ -f .jinx-parameters ]; then
    if ! [ "${ARCH}" = "$(. ./.jinx-parameters && echo "${JINX_ARCH}")" ]; then
        echo "error: Jinx architecture and build dir derived architecture mismatch. Delete build dir." 1>&2
        exit 1
    fi
fi

# Build the sysroot with jinx, and make sure the packages the particular
# target needs.
set -f
as_root rm -rf sysroot

if ! [ -f .jinx-parameters ]; then
    "${source_dir}"/jinx init "${source_dir}" ARCH="${ARCH}"
fi

# jinx download doesnt support globbing so we need to manually expand it.
if [[ "$PKGS_TO_INSTALL" =~ "\*" ]]; then
    PKGS_TO_INSTALL=$(ls "${source_dir}"/recipes)
fi

# Downloading certain packages can fail, like when having a newer version
# locally than the remote, so we have to go one by one and build if not found.
for pack in "base $PKGS_TO_INSTALL"; do
    "${source_dir}"/jinx download $pack || "${source_dir}"/jinx update -b $pack
done

as_root "${source_dir}"/jinx install "sysroot" base $PKGS_TO_INSTALL

set +f

"${source_dir}"/jinx update -b host:limine

if [ "$ARCH" = x86_64 ]; then
    "${source_dir}"/jinx update -b host:memtest86+
fi

# Prepare the iso and boot directories.
rm -rf iso_root
mkdir -p iso_root/boot

# Allocate the image. If a size is passed, we just use that size, else, we try
# to guesstimate calculate a rough size.
# Try to not use fractional sizes (3.X for example) since certain Linux distros
# like debian struggle to use it.
if [ -z "$IMAGE_SIZE" ]; then
    IMAGE_SIZE=700M
fi
if [ -z "$IMAGE_NAME" ]; then
    IMAGE_NAME=gloire.iso
fi
fallocate -l "${IMAGE_SIZE}" iso_root/boot/gloire.ext

# Copy the bootloader wallpaper and kernel to the ISO root.
cp "${source_dir}"/artwork/background.png iso_root/boot/
cp sysroot/usr/share/ironclad/ironclad iso_root/boot/

# Architecture specific parts of the image. Only x86_64 boots by BIOS as well
# as by UEFI, so only it gets a boot catalog, and only it has a memory tester.
LIMINE_BIOS=
XORRISO_BIOS_FLAGS=
case "$ARCH" in
    riscv64)
        LIMINE_EFI="BOOTRISCV64.EFI"
        ;;
    x86_64)
        LIMINE_EFI="BOOTX64.EFI BOOTIA32.EFI"
        LIMINE_BIOS="limine-bios.sys limine-bios-cd.bin"
        XORRISO_BIOS_FLAGS="-b boot/limine/limine-bios-cd.bin -no-emul-boot -boot-load-size 4 -boot-info-table"
        ;;
esac

# Install the boot binaries required by the target.
rm -rf limine-tmp
mkdir limine-tmp
( cd limine-tmp && tar -xf "$(ls -1 ../host-pkgs/limine-*.xbps | sort -Vr | head -1)" )
limine_dir=limine-tmp/usr/local/share/limine
mkdir -p iso_root/boot/limine iso_root/EFI/BOOT
cp "${limine_dir}"/limine-uefi-cd.bin iso_root/boot/limine/
for f in $LIMINE_BIOS; do
    cp "${limine_dir}/${f}" iso_root/boot/limine/
done
for f in $LIMINE_EFI; do
    cp "${limine_dir}/${f}" iso_root/EFI/BOOT/
done

if [ "$ARCH" = x86_64 ]; then
    rm -rf memtest-tmp
    mkdir memtest-tmp
    ( cd memtest-tmp && tar -xf "$(ls -1 ../host-pkgs/memtest86+-*.xbps | sort -Vr | head -1)" )
    cp memtest-tmp/boot/memtest.bin iso_root/boot/
fi

# Generate the config file. Take into account that there may not be a graphical
# option, and that non x86 ports will not have memtest.
CONFIG_TEMP="$(mktemp)"
cat << 'EOF' > "$CONFIG_TEMP"
timeout: 5
wallpaper: boot():/boot/background.png
wallpaper_style: stretched

${KERNEL_PATH}=boot():/boot/ironclad
${PROTOCOL}=limine

/Gloire - Live TTY only
    protocol: ${PROTOCOL}
    path: ${KERNEL_PATH}
    cmdline: init=/bin/env root=ramdev1 initargs="runlevel=console-multiuser /sbin/init"
    module_path: $boot():/boot/gloire.ext.gz

/Advanced options for Gloire
    //Gloire - Live TTY Debug (noaslr)
        protocol: ${PROTOCOL}
        path: ${KERNEL_PATH}
        cmdline: init=/bin/env root=ramdev1 initargs="runlevel=console-multiuser /sbin/init" noaslr
        module_path: $boot():/boot/gloire.ext.gz

    //Gloire - Live Emergency shell (noaslr)
        protocol: ${PROTOCOL}
        path: ${KERNEL_PATH}
        cmdline: init=/bin/gcon root=ramdev1 noaslr
        module_path: $boot():/boot/gloire.ext.gz
EOF

if [ "$ARCH" = x86_64 ]; then # Assume its only defined for riscv64.
   cat << 'EOF' >> "$CONFIG_TEMP"

/Memory test (memtest86+)
    protocol: linux
    kernel_path: boot():/memtest.bin
EOF
fi
cp "$CONFIG_TEMP" iso_root/boot/limine.conf
rm "$CONFIG_TEMP"

# Add init system config.
as_root mkdir -p sysroot/etc/epoch
as_root sh -c "
cat << 'EOF' >> sysroot/etc/epoch/epoch.conf
# https://universe2.us/epochconfig.html

Hostname=FILE /etc/hostname
DefaultRunlevel=graphical-multiuser
DisableCAD=false
EnableLogging=true
BlankLogOnBoot=true

ObjectID=mounting
   ObjectDescription=Mounting /etc/fstab partitions
   ObjectStartCommand=mount -a
   ObjectStopCommand=NONE
   ObjectStartPriority=1
   ObjectStopPriority=0
   ObjectEnabled=true
   ObjectRunlevels=graphical-multiuser console-multiuser
   ObjectOptions=RAWDESCRIPTION

ObjectID=clear_tmp
   ObjectDescription=Clearing /tmp and /run
   ObjectStartCommand=rm -rvf /tmp/* &>/dev/null && rm -rvf /run/* &>/dev/null
   ObjectStopCommand=NULL
   ObjectStartPriority=2
   ObjectStopPriority=0
   ObjectEnabled=true
   ObjectRunlevels=graphical-multiuser console-multiuser
   ObjectOptions=RAWDESCRIPTION

ObjectID=xbps_reconf
   ObjectDescription=Running first boot configuration (if needed)
   ObjectStartCommand=gloire-first-boot
   ObjectStopCommand=NONE
   ObjectStartPriority=3
   ObjectStopPriority=0
   ObjectEnabled=true
   ObjectRunlevels=graphical-multiuser console-multiuser
   ObjectOptions=RAWDESCRIPTION

ObjectID=powerd
   ObjectDescription=power management daemon
   ObjectStartCommand=/usr/bin/powerd
   ObjectStopCommand=PID
   ObjectStartPriority=4
   ObjectStopPriority=4
   ObjectEnabled=true
   ObjectRunlevels=graphical-multiuser console-multiuser
   ObjectOptions=SERVICE

ObjectID=gcon
   ObjectDescription=gcon
   ObjectStartCommand=gcon
   ObjectStopCommand=PID
   ObjectStartPriority=5
   ObjectStopPriority=5
   ObjectEnabled=true
   ObjectRunlevels=console-multiuser
   ObjectOptions=FORK

ObjectID=killall5_soft
   ObjectDescription=Terminating all processes
   ObjectStopCommand=killall5 -15 && sleep 5
   ObjectStartPriority=0
   ObjectStopPriority=6
   ObjectEnabled=true
   ObjectOptions=HALTONLY RAWDESCRIPTION

ObjectID=killall5
   ObjectDescription=Killing all processes
   ObjectStopCommand=killall5 -9 && sleep 5
   ObjectStartPriority=0
   ObjectStopPriority=7
   ObjectEnabled=true
   ObjectOptions=HALTONLY RAWDESCRIPTION
EOF
"

# Add /etc/issue and /etc/motd for flare and valuable info.
as_root sh -c "
cat << 'EOF' >> sysroot/etc/issue
                  &#BGPPPPPG#&
               B5?77!!?YJJ7!7YBB&
            &G5YJ77!7JYYYYYBPJ&PY#
          #PYYYYYY?!?YYYYY7?7JP5JJ
         B?YYYYYY7!!7JYYYYJ!!?JJJ5
  &&    B7?J?77?7!!!!!77777!7Y5YYBBPGGG&
 G77?YBB!!!!!!!!!!!!!JYJ??7JYJJY# PYPPG&    Welcome to [1;35mGloire[0m's
 J777JB?!7JJ???!!!7?JYYYYYPJ!7JB            Live ISO!
 GYYG #JJJJJ??7!!!JYYY5PGB&GB&
    #Y!?GB5YYJY5PG###&
    GJJP

Gloire is an OS built with the [1mIronclad[0m kernel and using [1;31mGNU[0m tools for the userland.
It is 100% freedom-respecting free/libre software, and distributed following
the GNU Free System Distribution Guidelines.

Gloire and Ironclad come with ABSOLUTELY NO WARRANTY, to the extent permitted
by applicable law.

Available users for login in this image are 'user' and 'root', both have no
passwords.
EOF
"

as_root sh -c "
cat << 'EOF' >> sysroot/etc/motd
Please report any issues at <https://codeberg.org/Ironclad/Gloire/issues>.

Be aware networking interfaces are blocked by default, check the command
'ifconfig' and its help command, 'ifconfig -h'.
Check other differences between a Linux and Gloire system at
<https://codeberg.org/Ironclad/Gloire/wiki/Differences-with-GNU-Linux>.

'gloire-install' is provided for installing a final Gloire system.

Thanks in advance, and [1;34mhave a nice time around[0m!
EOF
"

as_root sh -c "
cat << 'EOF' >> sysroot/etc/hostname
gloirelive
EOF
"

# Create the initramfs filesystem out of the system root.
# TODO: Once ready, move to ext4, now its ext2 only.
as_root mkfs.ext2 -d sysroot iso_root/boot/gloire.ext

# Compress the filesystem to save space. -n keeps the timestamp and the name of
# the input out of the header, so that the same sysroot yields the same image.
gzip -n iso_root/boot/gloire.ext

# Delete a half-written image rather than leave behind something that looks
# like a finished one. The bootloader is only installed at the very end, so an
# image is not usable until every step below has run.
rm -f "$IMAGE_NAME"
trap 'rm -f "$IMAGE_NAME"' EXIT HUP INT TERM

xorriso -as mkisofs -R -r -J $XORRISO_BIOS_FLAGS \
    -hfsplus -apm-block-size 2048 \
    --efi-boot boot/limine/limine-uefi-cd.bin \
    -efi-boot-part --efi-boot-image --protective-msdos-label \
    iso_root -o "$IMAGE_NAME"

if [ "$ARCH" = x86_64 ]; then
    limine-tmp/usr/local/bin/limine bios-install "$IMAGE_NAME"
fi

trap - EXIT HUP INT TERM

rm -rf limine-tmp memtest-tmp

sync
