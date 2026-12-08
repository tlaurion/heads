#!/bin/bash
# Retrieve the sealed HOTP secret from the TPM NVRAM and read the counter from
# /boot, unseal the secret and compute the hotp

. /etc/functions.sh

HOTP_SECRET="/tmp/secret/hotp.key"

mount_boot_or_die() {
	TRACE_FUNC
	# Mount local disk if it is not already mounted
	if ! grep -q /boot /proc/mounts; then
		mount -o ro /boot ||
			DIE "Unable to mount /boot"
	fi
}

TRACE_FUNC

# Read the HOTP counter from the /boot file instead of the TPM, separate from
# the Heads rollback counter, to avoid sharing one counter.
# get the current value of the HOTP counter from the file
if [ "$CONFIG_TPM" != "y" ]; then
  mount_boot_or_die
fi

if ! hotp_counter_value="$(read_hotp_counter)"; then
  # fail_unseal was already called now we just exit
	exit 1
fi

# End-of-life guards (see doc/tpm.md, "Monotonic counters"). On TPM2 the
# raw hex from read_hotp_counter carries the state; on the no-TPM file and
# TPM1.2 sealed-blob paths the counter is a shell-arithmetic number with a
# 64-bit ceiling.
if [ "$CONFIG_TPM" = "y" ] && [ "$CONFIG_TPM2_TOOLS" = "y" ] && [ -r /tmp/hotp_counter.hex ]; then
  case "$(tr -d ' \n' </tmp/hotp_counter.hex)" in
  0000000000000000)
    # Impossible on a fresh TPM (the first increment yields 1): the
    # counter wrapped at a previous increment and the dongle is still
    # at its pre-wrap value, so verification cannot succeed. Point the
    # user at regeneration instead of failing with a generic mismatch.
    fail_unseal "TPM HOTP counter wrapped; regenerate your TOTP/HOTP secret (Options -> TPM/TOTP/HOTP Options -> Generate new TOTP/HOTP secret) to re-sync the security dongle" || exit 1
    ;;
  ffffffffffffffff)
    # This boot's increment will wrap the counter permanently.
    WARN "TPM HOTP counter is at its maximum: this boot's increment will wrap it to 0; regenerate your TOTP/HOTP secret at the next opportunity to keep the security dongle in sync"
    ;;
  esac
elif [ "$hotp_counter_value" -ge 9223372036854775807 ]; then
  fail_unseal "HOTP counter is at its storage maximum; regenerate your TOTP/HOTP secret (Options -> TPM/TOTP/HOTP Options -> Generate new TOTP/HOTP secret) to reset it" || exit 1
fi

if [ "$CONFIG_TPM" = "y" ]; then
	if [ "$CONFIG_TPM2_TOOLS" = "y" ]; then
		# ensure primary handle exists before any TPM2 operation, to keep
		# messaging consistent with unseal-totp.sh
		if [ ! -f "/tmp/secret/primary.handle" ]; then
			fail_unseal "Unable to unseal HOTP secret from TPM; no TPM primary handle. Reset the TPM (Options -> TPM/TOTP/HOTP Options -> Reset the TPM in the GUI)." || exit 1
		fi
	fi
	DEBUG "Unsealing HOTP secret reuses TOTP sealed secret..."
	# debug unseal too; no password argument
	STATUS "Unsealing HOTP secret from TPM"
	if ! DO_WITH_DEBUG tpmr.sh unseal 4d47 0,1,2,3,4,7 312 "$HOTP_SECRET"; then
		if counter_readable; then
			fail_unseal "Unable to unseal HOTP secret from TPM; TPM rollback counter intact. Use the GUI menu (Options -> TPM/TOTP/HOTP Options -> Generate new TOTP/HOTP secret) to reseal." || exit 1
		else
			fail_unseal "Unable to unseal HOTP secret from TPM; TPM rollback counter broken or missing, reset TPM (see Options -> TPM/TOTP/HOTP Options -> Reset the TPM) and then generate a new secret." || exit 1
		fi
	fi
	STATUS_OK "HOTP secret unsealed from TPM"
else
	# without a TPM, generate a secret based on the SHA-256 of the ROM
	secret_from_rom_hash >"$HOTP_SECRET" || fail_unseal "Reading ROM failed" || exit 1
fi

# Truncate the secret if it is longer than the maximum HOTP secret
truncate_max_bytes 20 "$HOTP_SECRET"

if ! hotp "$hotp_counter_value" <"$HOTP_SECRET"; then
	shred -n 10 -z -u "$HOTP_SECRET" 2>/dev/null
	fail_unseal 'Unable to compute HOTP hash?' || exit 1
fi

shred -n 10 -z -u "$HOTP_SECRET" 2>/dev/null

increment_hotp_counter "$hotp_counter_value" > /dev/null || DIE "Unable to increment hotp counter"

exit 0
