# Run the storage CLI directly in tests that only source the backup functions.
source operations/backup.sh
vps_engine() {
    [[ $1 == cb_storage ]] || return 1
    shift
    python3 -IB tools/cb_storage.py "$@"
}
