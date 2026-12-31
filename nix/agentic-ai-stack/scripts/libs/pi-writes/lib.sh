# Writes into the pi-owned tree.
#
# The launcher and the shell both need to place a file under /var/lib/pi
# without the invoking user having (or needing) write access there: the
# invoking user's shell opens the SOURCE, and only `tee` runs as `pi`.

# write_as_pi PATH SOURCE: pipes SOURCE's contents into a pi-owned file at PATH.
# shellcheck disable=SC2329
write_as_pi() {
  # The invoking user's shell opens $2 before exec'ing sudo; `pi` never needs
  # read access to it.
  # shellcheck disable=SC2024
  sudo -u pi tee "$1" <"$2" >/dev/null
}
