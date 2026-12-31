# shellcheck disable=SC2329
write_as_pi() {
  # shellcheck disable=SC2024
  sudo -u pi tee "$1" <"$2" >/dev/null
}
