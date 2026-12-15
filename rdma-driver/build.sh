#!/bin/bash
# SPDX-License-Identifier: GPL-2.0 or Linux-OpenIB
# Copyright (c) 2015 - 2025 Intel Corporation

print_usage() {
	echo
	echo "usage: $0 {ofed} {noinstall} {sparse} {<dir> ...}"
	echo "    ofed      - compile using OFED 4.17 or above modules"
	echo "    noinstall - skip driver installation"
	echo "    sparse    - enforce source code checks (requires sparse)"
	echo "    dir       - extra directory to be searched for header files"
	exit 1
}

get_suse_local_ver() {
	CONFIG_SUSE_KERNEL=`grep " CONFIG_SUSE_KERNEL " $1 | cut -d' ' -f3`
	if [ "$CONFIG_SUSE_KERNEL" == "1" ]; then
		LV=`grep " CONFIG_LOCALVERSION " $1 | cut -d'-' -f2 | sed 's/\.g[[:xdigit:]]\{7\}//'`
		LV_A=`echo $LV | cut -d'.' -f1`
		LV_B=`echo $LV | cut -s -d'.' -f2`
		LV_C=`echo $LV | cut -s -d'.' -f3`
		SLE_LOCALVERSION_CODE=$((LV_A * 65536 + LV_B * 256 + LV_C))
	else
		SLE_LOCALVERSION_CODE=0
	fi
}

cmd_initrd() {
	echo "Updating initramfs..."
	if which dracut > /dev/null 2>&1 ; then
		echo 'dracut --force --omit-drivers  "irdma i40iw"'
		echo "omit_drivers+=\" irdma i40iw \"" > /etc/dracut.conf.d/irdma_omit.conf
		dracut --force --omit-drivers  "irdma i40iw"
	elif which update-initramfs > /dev/null 2>&1 ; then
		echo "update-initramfs -u -k $(uname -r)"
		update-initramfs -u -k $(uname -r)
	else
		echo "Unable to update initramfs. You may need to do this manually."
	fi
}

check_mlnx_compat() {
	if grep -q "mlx_backport" /proc/kallsyms; then
		USE_OFED=1
		USE_MLNX_COMPAT=1
	fi
	if [ -e /usr/src/ofa_kernel/$(uname -m)/$(uname -r) ]; then
		MLNX_SRC_PREFIX="/usr/src/ofa_kernel/$(uname -m)/$(uname -r)"
	elif [ -e /usr/src/ofa_kernel/default ]; then
		MLNX_SRC_PREFIX="/usr/src/ofa_kernel/default"
	fi
	echo "DOCA-OFED compatibiltiy needed: ${USE_MLNX_COMPAT}"
	if [ "$USE_MLNX_COMPAT" == "1" ]; then
		echo "DOCA-OFED src location: ${MLNX_SRC_PREFIX}"
	fi
}

USE_OFED=0
# Determine if we need MLNX compatibility
USE_MLNX_COMPAT=0
NO_INSTALL=0
CHECK=0
CHECK_FLAGS=
EXTRA_INCS=
ARM_OPTS=

for arg in "$@"; do
	if [ "$arg" == "ofed" ]; then
		USE_OFED=1
	elif [ "$arg" == "noinstall" ]; then
		NO_INSTALL=1
	elif [ "$arg" == "sparse" ]; then
		CHECK=1
		CHECK_FLAGS="-fdiagnostic-prefix -D__CHECK_ENDIAN__ -Wsparse-error"
	elif [ -d "$arg" ]; then
		EXTRA_INCS+="-I${arg} "
	fi
done

MLNX_SRC_PREFIX="/usr/src/ofa_kernel/default"


check_mlnx_compat
# Use KSRC if defined.
if [ -z "$KSRC" ]; then

	if [ -z "$BUILD_KERNEL" ]; then
		BUILD_KERNEL=`uname -r`
	fi

	if [ -e /usr/src/kernels/linux-$BUILD_KERNEL/include/config ]; then
		KSRC="/usr/src/kernels/linux-$BUILD_KERNEL/"
	elif [ -e /usr/src/kernels/$BUILD_KERNEL/include/config ]; then
		KSRC="/usr/src/kernels/$BUILD_KERNEL/"
	elif [ -e /lib/modules/$BUILD_KERNEL/build/include/config ]; then
		KSRC="/lib/modules/$BUILD_KERNEL/build/"
	fi

	if [ -z "$KSRC" ]; then
		BUILD_KERNEL=`uname -r | sed 's/\([0-9]*\.[0-9]*\)\..*/\1/'`
		if [ -e /usr/src/kernels/linux-$BUILD_KERNEL/include/config ]; then
			KSRC="/usr/src/kernels/linux-$BUILD_KERNEL/"
		elif [ -e /usr/src/kernels/$BUILD_KERNEL/include/config ]; then
			KSRC="/usr/src/kernels/$BUILD_KERNEL/"
		elif [ -e /lib/modules/$BUILD_KERNEL/build/include/config ]; then
			KSRC="/lib/modules/$BUILD_KERNEL/build/"
		fi
	fi

	if [ -z "$KSRC" ]; then
		echo "Invalid kernel src. Expected: ${BUILD_KERNEL}"
		KSOURCES=`ls -w 1 /usr/src/kernels/ ; ls -w 1 /lib/modules/`
		echo "Found: ${KSOURCES}"
		exit 1
	fi

	export KSRC
else
	if [ -z "$BUILD_KERNEL" ]; then
		found=0
		BUILD_KERNEL=`uname -r`
		if [ -e /usr/src/kernels/linux-$BUILD_KERNEL/include/config ]; then
			found=1
		elif [ -e /usr/src/kernels/$BUILD_KERNEL/include/config ]; then
			found=1
		elif [ -e /lib/modules/$BUILD_KERNEL/build/include/config ]; then
			found=1
		fi

		if [ $found -ne 1 ]; then
			BUILD_KERNEL=`uname -r | sed 's/\([0-9]*\.[0-9]*\)\..*/\1/'`
			if [ -e /usr/src/kernels/linux-$BUILD_KERNEL/include/config ]; then
				found=1
			elif [ -e /usr/src/kernels/$BUILD_KERNEL/include/config ]; then
				found=1
			elif [ -e /lib/modules/$BUILD_KERNEL/build/include/config ]; then
				found=1
			fi
		fi
		if [ $found -ne 1 ]; then
			echo Cannot find BUILD_KERNEL
			exit 1
		fi
	fi
fi

if [ -n "$SYSROOT" ]; then
	MODDIR=$SYSROOT/lib/modules/$BUILD_KERNEL
else
	MODDIR=/lib/modules/$BUILD_KERNEL
fi

echo "BUILD_KERNEL: $BUILD_KERNEL"
echo "MODDIR: $MODDIR"

if [ -e ${KSRC}/include/linux/kconfig.h ]; then
	INCLUDE_KCONF_HDR="-include ${KSRC}/include/linux/kconfig.h"
	export INCLUDE_KCONF_HDR
fi

if [ -e ${KSRC}/include/generated/autoconf.h ]; then
	INCLUDE_AUTOCONF_HDR="-include ${KSRC}/include/generated/autoconf.h"
	export INCLUDE_AUTOCONF_HDR
	export CONFFILE=${KSRC}/include/generated/autoconf.h
	get_suse_local_ver "${KSRC}/include/generated/autoconf.h"
elif [ -e ${KSRC}/include/linux/autoconf.h ]; then
	INCLUDE_AUTOCONF_HDR="-include ${KSRC}/include/linux/autoconf.h"
	export INCLUDE_AUTOCONF_HDR
	export CONFFILE=${KSRC}/include/linux.autoconf.h
	get_suse_local_ver "${KSRC}/include/linux/autoconf.h"
fi

if [ -e ${KSRC}/include/generated/utsrelease.h ]; then
	UTSRELEASE_HDR="-include ${KSRC}/include/generated/utsrelease.h"
	export UTSRELEASE_HDR
fi


# Generate irdma_kcompat_gen.h
chmod +x $PWD/src/irdma/kcompat-generator.sh
GSRC=$KSRC
if [ ! -d ${KSRC}/include/rdma ]; then
	echo "Detect other Debian/SLES include directory using KSRC..."
	# detect other SLES include directory using KSRC
	t=$(dirname $KSRC)/$(basename $KSRC)
	if [ -L "$t" ]; then
		# a symlink
		t=$(readlink -f $t)
	fi
	# SLES
	t=${t%-obj*}
	# Debian
	t=${t/-amd64/-common}
	if [ -d ${t}/include/rdma ]; then
		GSRC=$t
	fi
fi

# If using doca-ofed, we want to look in the ofa-kernel folder first
if [ "$USE_MLNX_COMPAT" == "1" ]; then
	export KSRC_ADDTL="${MLNX_SRC_PREFIX}"
	echo "KSRC_ADDTL: $KSRC_ADDTL"
fi

echo "KSRC: $KSRC"
echo "GSRC: $GSRC"

if [ "$USE_MLNX_COMPAT" == "1" ]; then
	# Look in ofa-kernel first to handle redefinitions/substitutions
	OUT=$PWD/src/irdma/irdma_kcompat_gen.h KSRC=${KSRC_ADDTL} KSRC_ADDTL=${GSRC} QUIET_COMPAT=1 $PWD/src/irdma/kcompat-generator.sh
else
	OUT=$PWD/src/irdma/irdma_kcompat_gen.h KSRC=$GSRC QUIET_COMPAT=1 $PWD/src/irdma/kcompat-generator.sh
fi

if [ $? -ne 0 ]; then
	echo "Failed to generate $PWD/src/irdma/irdma_kcompat_gen.h"
	exit 1
fi
make -C $KSRC CFLAGS_MODULE="${EXTRA_INCS}" M=$PWD/src/irdma clean

which nproc > /dev/null 2>&1
if [ $? -ne 0 ]; then
	nproc=1
else
	nproc=`nproc`
fi

# Run compile-time source code checks if 'sparse' tool is installed
if [ $CHECK -eq 1 ]; then
	SPARSE=`which sparse`
	if [ -n "$SPARSE" ]; then
		echo "Building with source code checker (sparse) enabled"
	else
		echo "Unable to run source code checks if 'sparse' tool is not installed"
		exit 1
	fi
fi

if [ -e "$MODDIR/extern-symvers/intel_auxiliary.symvers" -a \
     -e "$MODDIR/extern-symvers/auxiliary.symvers" ]; then
	echo "WARNING: Two incompatible auxiliary bus drivers installed"
	echo "The irdma driver may not load or may not operate properly"
	ls $MODDIR/extern-symvers/*
fi

if [ -e "$MODDIR/extern-symvers/intel_auxiliary.symvers" ]; then
	KBUILD_EXTRA_SYMBOLS="$MODDIR/extern-symvers/intel_auxiliary.symvers"
	export KBUILD_EXTRA_SYMBOLS
elif [ -e "$MODDIR/extern-symvers/auxiliary.symvers" ]; then
	KBUILD_EXTRA_SYMBOLS="$MODDIR/extern-symvers/auxiliary.symvers"
	export KBUILD_EXTRA_SYMBOLS
fi

if [ "$USE_OFED" == "1" ]; then
	if [ -z "$OFED_OPENIB_PATH" ]; then
		if [ "$USE_MLNX_COMPAT" == "1" ]; then
			OFED_OPENIB_PATH="${MLNX_SRC_PREFIX}"
		else
			OFED_OPENIB_PATH="/usr/src/openib"
		fi
	fi
	if [ ! -e $OFED_OPENIB_PATH ]; then
		echo "Please install OFED development package"
		print_usage
	fi

	if [ -z "$OFED_VERSION_CODE" ]; then
		# DOCA might add additional strings so cut might not work universally.
		# DOCA 3.6.0 removed ofed-scripts (ofed_info), so fall back to reading
		# CONFIG_MLNX_DRIVER_VERSION from OFED_OPENIB_PATH's generated headers.
		RAW_VER=""
		if command -v ofed_info >/dev/null 2>&1; then
			RAW_VER=$(ofed_info -s 2>/dev/null | sed -nE 's/.*-([0-9]+\.[0-9]+)-.*/\1/p' | head -n 1)
		fi
		if [ -z "$RAW_VER" ]; then
			DRV_VER=""
			if [ -f "$OFED_OPENIB_PATH/include/generated/autoconf.h" ]; then
				DRV_VER=$(sed -nE 's/^#define[[:space:]]+CONFIG_MLNX_DRIVER_VERSION[[:space:]]+"([^"]+)".*/\1/p' "$OFED_OPENIB_PATH/include/generated/autoconf.h" | tail -n 1)
			fi
			if [ -z "$DRV_VER" ] && [ -f "$OFED_OPENIB_PATH/configure.mk.kernel" ]; then
				DRV_VER=$(sed -nE 's/^CONFIG_MLNX_DRIVER_VERSION=(.+)/\1/p' "$OFED_OPENIB_PATH/configure.mk.kernel" | tail -n 1)
			fi
			if [[ "$DRV_VER" =~ ^([0-9]{2})([0-9]{2})\. ]]; then
				RAW_VER="${BASH_REMATCH[1]}.${BASH_REMATCH[2]}"
			elif [[ "$DRV_VER" =~ ^([0-9]+\.[0-9]+)\. ]]; then
				RAW_VER="${BASH_REMATCH[1]}"
			fi
		fi
		if [[ ! "$RAW_VER" =~ ^[0-9]+\.[0-9]+$ ]]; then
			echo "Failed to determine OFED version (ofed_info unavailable and CONFIG_MLNX_DRIVER_VERSION '${DRV_VER}' unrecognized in $OFED_OPENIB_PATH)"
			exit 1
		fi
		IFS='.' read -r V1 V2 <<< "$RAW_VER"
		OFED_VERSION_CODE=$(( (10#$V1 << 16) + (10#$V2 << 8) ))
		if [ "$USE_MLNX_COMPAT" == "1" ]; then
			OFED_VER_STR="-D__DOCA_OFED__ -D__DOCA_OFED_${V1}_${V2}__"
		else
			OFED_VER_STR="-D__OFED_${V1}_${V2}__"
		fi
	fi

	if [ ${OFED_VERSION_CODE} -lt $(( (4 << 16) + (8 << 8) )) ]; then
		echo "Unsupported OFED version installed, requires 4.8 or above"
		exit 1
	fi

	KBUILD_EXTRA_SYMBOLS+=" $OFED_OPENIB_PATH/Module.symvers "
	export KBUILD_EXTRA_SYMBOLS

	INCLUDE_COMPAT_HDR="-include ${KSRC}/include/linux/auxiliary_bus.h -include $OFED_OPENIB_PATH/include/linux/compat-2.6.h -I$OFED_OPENIB_PATH/include -I$OFED_OPENIB_PATH/include/uapi"
	export INCLUDE_COMPAT_HDR

	# WA required to build RHEL OFED using gcc >= 5.x
	# - silence certain compilation warnings (for RHEL 7.4-7.6)
	KCFLAGS="-Wno-attributes -Wno-address-of-packed-member -Wno-missing-attributes "
	# - make the compiler pretend to be gcc 4.0.x (for RHEL 7.x)
	KCFLAGS+="-U__GNUC__ -D__GNUC__=4 -U__GNUC_MINOR__ -D__GNUC_MINOR__=0 "
	# WA to prevent including content of kcompat_generated_defs.h
	# from LAN or auxiliary_bus driver, as some macros defined there
	# may be in conflict in those defined in OFEDs compat.h.
	KCFLAGS+="-D_KCOMPAT_GENERATED_DEFS_H_ "
	# WA for warnings/errors when using gcc >= 14.x.
	KCFLAGS+="-Wno-address-of-packed-member -Wno-dangling-pointer -Wno-maybe-uninitialized "
	# WA for warnings/errors when using gcc >= 14.x (for RHEL 7.2 and/or
	# for old Linux kernels that do not specify C dialect in root Makefile.
	KCFLAGS+="-std=gnu99 "
	export KCFLAGS
	echo "KCFLAGS=$KCFLAGS"

	if [ ${OFED_VERSION_CODE} == $(( (4 << 16) + (8 << 8) )) ]; then
		make "CFLAGS_MODULE=-DMODULE -DSLE_LOCALVERSION_CODE=${SLE_LOCALVERSION_CODE} -D__OFED_4_8__ -DOFED_VERSION_CODE=${OFED_VERSION_CODE} ${EXTRA_INCS}" -j$nproc -C $KSRC M=$PWD/src/irdma W=1 C=$CHECK CF="$CHECK_FLAGS"
	else
		make "CFLAGS_MODULE=-DMODULE -DSLE_LOCALVERSION_CODE=${SLE_LOCALVERSION_CODE} -D__OFED_BUILD__ ${OFED_VER_STR} -DOFED_VERSION_CODE=${OFED_VERSION_CODE} ${EXTRA_INCS}" -j$nproc -C $KSRC M=$PWD/src/irdma W=1 C=$CHECK CF="$CHECK_FLAGS"
	fi
else
	# WA for missing perl modules in ACC SDK (errors in kernel-doc script)
	# WA for errors reported by sparse when building for ARM
	if [ "$ARCH" == "arm64" ]; then
		ARM_OPTS="KBUILD_EXTRA_WARN="
		CHECK=0
	fi

	# WA for warnings/errors when using gcc >= 15.x
	KCFLAGS="-Wno-address-of-packed-member -Wno-dangling-pointer -Wno-missing-attributes -Wno-maybe-uninitialized "
	export KCFLAGS
	echo "KCFLAGS=$KCFLAGS"

	make "CFLAGS_MODULE=-DMODULE -DSLE_LOCALVERSION_CODE=${SLE_LOCALVERSION_CODE} -DOFED_VERSION_CODE=${OFED_VERSION_CODE} ${EXTRA_INCS}" -j$nproc -C $KSRC M=$PWD/src/irdma W=1 C=$CHECK CF="$CHECK_FLAGS" $ARM_OPTS
fi

if [ $? -eq 0 ]; then
	if [ "$NO_INSTALL" == "0" ]; then
		make -C $KSRC CFLAGS_MODULE="${EXTRA_INCS}" M=$PWD/src/irdma INSTALL_MOD_DIR=updates/drivers/infiniband/hw/irdma C=$CHECK CF="$CHECK_FLAGS" modules_install
		if [ $? -eq 0 ]; then
			rmmod i40iw 2> /dev/null
			rm -f /lib/modules/$BUILD_KERNEL/kernel/drivers/infiniband/hw/i40iw/i40iw.ko 2> /dev/null
			rm -f /lib/modules/$BUILD_KERNEL/updates/drivers/infiniband/hw/i40iw/i40iw.ko 2> /dev/null
			rm -f /lib/modules/$BUILD_KERNEL/kernel/drivers/infiniband/hw/i40iw/i40iw.ko.xz 2> /dev/null
			rm -f /lib/modules/$BUILD_KERNEL/updates/drivers/infiniband/hw/i40iw/i40iw.ko.xz 2> /dev/null
			echo "Creating /etc/modprobe.d/irdma.conf file ..."
			mkdir -p "/etc/modprobe.d/"
			if [ -e "/etc/modprobe.d/irdma.conf" ]; then
				if [ "" = "$(grep 'blacklist i40iw' /etc/modprobe.d/irdma.conf)" ]; then
					echo "blacklist i40iw"  >>  "/etc/modprobe.d/irdma.conf"
					echo "alias i40iw irdma" >> "/etc/modprobe.d/irdma.conf"
				fi
			else
				echo "blacklist i40iw"  >  "/etc/modprobe.d/irdma.conf"
				echo "alias i40iw irdma" >> "/etc/modprobe.d/irdma.conf"
			fi
			depmod -a
			cmd_initrd
		else
			exit 1
		fi
	fi
else
	exit 1
fi
