# Only the selected distribution archive is visible to the resolver.
install_distro_packages() {
    /usr/bin/python3 -IB "$(dirname -- "${BASH_SOURCE[0]}")/packages.py" "$@"
}
