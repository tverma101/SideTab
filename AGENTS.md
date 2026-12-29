# SideTab

## Live repairs

- A request to fix the running SideTab end to end includes rebuilding and installing the affected app from this task’s checkout on the requested Mac or connected tablet. Treat a source-only request, review, or diagnosis according to its stated scope.
- For Mac host changes, build with `./scripts/build_mac.sh`, then install with `./scripts/install_mac.sh --launch`. The standard target is `/Applications/SideScreen.app`. Before installing, record the current process path and binary UUIDs. Check both `/Applications` and `~/Applications` for SideScreen copies, and quit the running host gracefully so it can restore tablet settings. Preserve any older copy moved aside for rollback.
- For Android changes, identify the intended tablet using `adb devices -l`, then use `SIDESCREEN_ADB_SERIAL=<serial> ./scripts/install_android.sh`. For a Mac-only fix, use the existing Android client for the live test.
- After install, verify that the running Mac process is from the intended bundle and that its executable UUID matches the rebuilt artifact. When installing Android, verify the installed APK against the build on the selected tablet. Two SideScreen bundles can report the same version while containing different features.
- Exercise the reported failure through the running Mac host and connected tablet. For Night Light, observe the Samsung panel’s on/off and warmth from Mac Night Shift changes, then verify that quitting or disconnecting restores the tablet’s Eye comfort settings. Restore any temporary test preferences and leave the repaired stream connected when it was connected at the start.
- Report build, installation, running binary, and live behavior as separate evidence. If any step is blocked, name its exact blocker and report the last verified state.
