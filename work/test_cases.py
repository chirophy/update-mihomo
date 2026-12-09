"""Named scenarios shared by the runner and the delivery check."""
CASES = [
    'success', 'already_latest', 'api_fail', 'asset_fail', 'sha_mismatch',
    'gzip_bad', 'version_mismatch', 'new_exec_fails', 'config_fail',
    'config_timeout', 'restart_fail', 'late_crash', 'wrong_running_exe',
    'rollback_fail', 'stop_fails', 'replace_fail', 'term_after_replace',
    'permission', 'wrong_arch', 'lock_busy', 'missing_unit', 'inactive',
    'unit_user', 'chroot', 'wrong_config', 'wrong_process', 'extra_flag',
    'clash_environment', 'missing_binary', 'backup_not_directory', 'prerelease',
    'draft', 'missing_digest', 'wrong_asset_url', 'missing_asset',
    'invalid_json', 'malformed_tag', 'size_mismatch', 'newer_local',
    'fallback_asset', 'custom_config', 'relative_path', 'invalid_timeout',
    'hash_filename_escape', 'backup_corrupt', 'restore_corrupt',
    'read_user_fail', 'read_dynamic_user_fail', 'read_root_dir_fail',
    'read_root_image_fail', 'sleep_fail',
]
