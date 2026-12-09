# Shh development workflow. Use `just --list` for the composable lifecycle.
# Presets target the dedicated simulators; pass udid=... for another simulator or device.

set shell := ["bash", "-euo", "pipefail", "-c"]

xcode_developer_dir := env_var_or_default("DEVELOPER_DIR", "/Applications/Xcode.app/Contents/Developer")
iphone_udid := env_var_or_default("IPHONE_UDID", `DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" xcrun simctl list devices available -j 2>/dev/null | python3 -c 'import json, sys; data=json.load(sys.stdin); print(next((d.get("udid", "") for ds in data.get("devices", {}).values() for d in ds if d.get("name") == "Shh Review iPhone" and d.get("isAvailable", True)), ""))' 2>/dev/null || true`)
ipad_udid := env_var_or_default("IPAD_UDID", `DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}" xcrun simctl list devices available -j 2>/dev/null | python3 -c 'import json, sys; data=json.load(sys.stdin); print(next((d.get("udid", "") for ds in data.get("devices", {}).values() for d in ds if d.get("name") == "Shh Review iPad" and d.get("isAvailable", True)), ""))' 2>/dev/null || true`)
derived_data := env_var_or_default("DERIVED_DATA_PATH", "build/DerivedData")
signing_identity := env_var_or_default("SIGNING_IDENTITY", "-")
signing_required := env_var_or_default("SIGNING_REQUIRED", "NO")
development_team := env_var_or_default("DEVELOPMENT_TEAM", "B7D575CY5M")

project := "Shh.xcodeproj"
app_scheme := "Shh"
test_scheme := "ShhAppTests"
bundle_id := "com.ervinpopescu.shh"

sim_helpers := '''
resolve_target() {
    device="${1#device=}"
    udid="${2#udid=}"
    if [[ -n "$udid" ]]; then
        target="$udid"
        return 0
    fi
    case "$device" in
        iphone) target="$3" ;;
        ipad) target="$4" ;;
        *)
            echo "Error: device must be iphone or ipad when udid is empty" >&2
            return 2
            ;;
    esac
}

simulator_status() {
    local target="$1"
    xcrun simctl list devices -j | TARGET_UDID="$target" python3 -c '
import json, os, sys
target = os.environ["TARGET_UDID"]
data = json.load(sys.stdin)
matches = [d for ds in data.get("devices", {}).values() for d in ds if d.get("udid") == target]
if not matches:
    sys.exit(1)
prefix = "available:" if matches[0].get("isAvailable", True) else "unavailable:"
print(prefix + matches[0].get("state", "Shutdown"))
'
}
'''

# Show all recipes and their arguments.
default:
    @just --list

# Check full Xcode, XcodeGen, Swift, Python, and simulator tooling.
doctor device="iphone" udid="":
    #!/usr/bin/env bash
    {{ sim_helpers }}
    developer_dir="{{ xcode_developer_dir }}"
    [[ -d "$developer_dir" ]] || { echo "Error: Xcode is unavailable at $developer_dir" >&2; exit 1; }
    export DEVELOPER_DIR="$developer_dir"
    for tool in xcodebuild xcrun xcodegen swift python3; do
        command -v "$tool" >/dev/null 2>&1 || { echo "Error: missing required tool: $tool" >&2; exit 1; }
    done
    bin/xcodebuild-locked -version
    resolve_target "{{ device }}" "{{ udid }}" "{{ iphone_udid }}" "{{ ipad_udid }}" || exit $?
    if [[ "$(simulator_status "$target" || true)" == available:* ]]; then
        echo "Simulator available: $target"
    else
        echo "Note: $target is not an available simulator; deploy/build will treat it as a physical device" >&2
    fi

# List simulator states and connected physical devices.
devices:
    #!/usr/bin/env bash
    developer_dir="{{ xcode_developer_dir }}"
    [[ -d "$developer_dir" ]] || { echo "Error: Xcode is unavailable at $developer_dir" >&2; exit 1; }
    export DEVELOPER_DIR="$developer_dir"
    command -v xcrun >/dev/null 2>&1 || { echo "Error: missing required tool: xcrun" >&2; exit 1; }
    echo "== Simulators =="
    xcrun simctl list devices
    echo
    echo "== Physical Devices =="
    if xcrun --find devicectl >/dev/null 2>&1; then
        xcrun devicectl list devices --timeout 5 2>&1 || echo "Note: devicectl failed to list physical devices"
    else
        echo "Note: devicectl is unavailable in this Xcode environment"
    fi

# Generate the ignored Xcode project from project.yml.
generate:
    #!/usr/bin/env bash
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    command -v xcodegen >/dev/null 2>&1 || { echo "Error: install XcodeGen first" >&2; exit 1; }
    xcodegen generate --spec project.yml

# Format Swift sources in the same paths used by lint and format-check.
format:
    #!/usr/bin/env bash
    command -v swift-format >/dev/null 2>&1 || { echo "Error: swift-format is required (install it with brew install swift-format)" >&2; exit 1; }
    swift-format format --in-place --recursive App FileProviderExtension LiveActivity Shared Sources Tests

# Check Swift formatting without changing files.
format-check:
    #!/usr/bin/env bash
    command -v swift-format >/dev/null 2>&1 || { echo "Error: swift-format is required (install it with brew install swift-format)" >&2; exit 1; }
    swift-format lint --recursive App FileProviderExtension LiveActivity Shared Sources Tests

# Run Swift formatting and shell-script diagnostics.
lint:
    #!/usr/bin/env bash
    set -euo pipefail
    just format-check
    command -v shellcheck >/dev/null 2>&1 || { echo "Error: shellcheck is required (install it with brew install shellcheck)" >&2; exit 1; }
    shellcheck Tests/*.sh

# Run the host-side Swift package unit and integration tests.
unit:
    #!/usr/bin/env bash
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    swift test --enable-code-coverage

# Run mutation testing on a Swift package target or file.
mutate target="ShhCore" file="" limit="":
    #!/usr/bin/env bash
    set -euo pipefail
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    target="{{ target }}"; target="${target#target=}"
    file="{{ file }}"; file="${file#file=}"
    limit="{{ limit }}"; limit="${limit#limit=}"
    args=(--target "$target")
    if [[ -n "$file" ]]; then
        args+=(--file "$file")
    fi
    if [[ -n "$limit" ]]; then
        args+=(--limit "$limit")
    fi
    exec python3 bin/swift-mutate.py "${args[@]}"

# Run formatting, lint, and host tests - the fast local quality gate.
check:
    #!/usr/bin/env bash
    set -euo pipefail
    just lint
    just unit

# Boot one selected simulator without erasing or resetting its data.
boot device="iphone" udid="":
    #!/usr/bin/env bash
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    {{ sim_helpers }}
    udid="{{ udid }}"; udid="${udid#udid=}"
    [[ -z "$udid" ]] || { echo "Error: boot accepts simulator presets only; use deploy-device for a physical device" >&2; exit 2; }
    resolve_target "{{ device }}" "" "{{ iphone_udid }}" "{{ ipad_udid }}" || exit $?
    sim_status=$(simulator_status "$target" || true)
    case "$sim_status" in
        available:Booted) ;;
        available:*) xcrun simctl boot "$target" ;;
        *)
            echo "Error: dedicated $device simulator is unavailable: $target" >&2
            exit 1
            ;;
    esac
    xcrun simctl bootstatus "$target" -b
    echo "Ready: $target"

# Build Shh for a preset simulator or an explicitly selected device.
build device="iphone" udid="":
    #!/usr/bin/env bash
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    {{ sim_helpers }}
    resolve_target "{{ device }}" "{{ udid }}" "{{ iphone_udid }}" "{{ ipad_udid }}" || exit $?
    simulator_state=$(simulator_status "$target" || true)
    case "$simulator_state" in
        available:*)
            destination="platform=iOS Simulator,id=$target"
            signing=(CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED="{{ signing_required }}" CODE_SIGN_IDENTITY="{{ signing_identity }}")
            ;;
        unavailable:*)
            echo "Error: simulator $target is unavailable; choose an available simulator or use a physical-device UDID" >&2
            exit 1
            ;;
        *)
            destination="platform=iOS,id=$target"
            signing=(-allowProvisioningUpdates DEVELOPMENT_TEAM="{{ development_team }}" CODE_SIGN_STYLE=Automatic)
            ;;
    esac
    mkdir -p "{{ derived_data }}"
    xcodegen generate --spec project.yml >/dev/null
    bin/xcodebuild-locked build \
        -project "{{ project }}" \
        -scheme "{{ app_scheme }}" \
        -destination "$destination" \
        -derivedDataPath "{{ derived_data }}" \
        -skipPackagePluginValidation \
        COMPILATION_CACHE_ENABLE_CACHING=YES \
        "${signing[@]}"

# Build and run the full app test scheme on one selected simulator.
test device="iphone" udid="":
    #!/usr/bin/env bash
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    {{ sim_helpers }}
    resolve_target "{{ device }}" "{{ udid }}" "{{ iphone_udid }}" "{{ ipad_udid }}" || exit $?
    if [[ "$(simulator_status "$target" || true)" != available:* ]]; then
        echo "Error: app tests require an available simulator: $target" >&2
        exit 1
    fi
    xcrun simctl boot "$target" 2>/dev/null || true
    xcrun simctl bootstatus "$target" -b
    mkdir -p "{{ derived_data }}" tmp/e2e
    result="tmp/e2e/$(date -u +%Y%m%dT%H%M%SZ)-$device-tests-$$.xcresult"
    destination="platform=iOS Simulator,id=$target"
    xcodegen generate --spec project.yml >/dev/null
    bin/xcodebuild-locked build-for-testing -project "{{ project }}" -scheme "{{ test_scheme }}" -destination "$destination" -derivedDataPath "{{ derived_data }}" -skipPackagePluginValidation -enableCodeCoverage YES COMPILATION_CACHE_ENABLE_CACHING=YES CODE_SIGNING_ALLOWED=YES CODE_SIGNING_REQUIRED="{{ signing_required }}" CODE_SIGN_IDENTITY="{{ signing_identity }}"
    bin/xcodebuild-locked test-without-building -project "{{ project }}" -scheme "{{ test_scheme }}" -destination "$destination" -derivedDataPath "{{ derived_data }}" -skipPackagePluginValidation -resultBundlePath "$result" -enableCodeCoverage YES
    echo "Result bundle: $result"

# Run one app-test class or method, for example test=ShhAppTests/AppContainerTests.
test-focused test="ShhAppTests/AppContainerTests" device="iphone" udid="":
    #!/usr/bin/env bash
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    {{ sim_helpers }}
    test="{{ test }}"; test="${test#test=}"
    resolve_target "{{ device }}" "{{ udid }}" "{{ iphone_udid }}" "{{ ipad_udid }}" || exit $?
    xcrun simctl boot "$target" 2>/dev/null || true
    xcrun simctl bootstatus "$target" -b
    mkdir -p "{{ derived_data }}" tmp/e2e
    result="tmp/e2e/$(date -u +%Y%m%dT%H%M%SZ)-focused-$$.xcresult"
    xcodegen generate --spec project.yml >/dev/null
    bin/xcodebuild-locked test -project "{{ project }}" -scheme "{{ test_scheme }}" -destination "platform=iOS Simulator,id=$target" -derivedDataPath "{{ derived_data }}" -skipPackagePluginValidation -only-testing:"$test" -resultBundlePath "$result" -enableCodeCoverage YES COMPILATION_CACHE_ENABLE_CACHING=YES
    echo "Result bundle: $result"

# CI-equivalent host, generic-device, and iPhone/iPad simulator validation.
ci:
    #!/usr/bin/env bash
    set -euo pipefail
    just unit
    just generate
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    mkdir -p "{{ derived_data }}"
    bin/xcodebuild-locked build -project "{{ project }}" -scheme "{{ app_scheme }}" -destination 'generic/platform=iOS' -derivedDataPath "{{ derived_data }}" -skipPackagePluginValidation COMPILATION_CACHE_ENABLE_CACHING=YES CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO
    bin/xcodebuild-locked build -project "{{ project }}" -scheme ShhFileProvider -destination 'generic/platform=iOS' -derivedDataPath "{{ derived_data }}" -skipPackagePluginValidation COMPILATION_CACHE_ENABLE_CACHING=YES CODE_SIGNING_ALLOWED=NO CODE_SIGN_IDENTITY="" CODE_SIGNING_REQUIRED=NO
    Tests/verify-app-icon.sh "{{ derived_data }}/Build/Products/Debug-iphoneos/Shh.app"
    Tests/verify-audio-permissions.sh "{{ derived_data }}/Build/Products/Debug-iphoneos/Shh.app"
    just test iphone
    just test ipad

# Build and install on a preset simulator or explicit simulator/device UDID.
deploy device="iphone" udid="":
    #!/usr/bin/env bash
    set -euo pipefail
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    {{ sim_helpers }}
    resolve_target "{{ device }}" "{{ udid }}" "{{ iphone_udid }}" "{{ ipad_udid }}"
    just build "$device" "$target"
    simulator_state=$(simulator_status "$target" || true)
    case "$simulator_state" in
        available:*)
            xcrun simctl boot "$target" 2>/dev/null || true
            xcrun simctl bootstatus "$target" -b
            xcrun simctl install "$target" "{{ derived_data }}/Build/Products/Debug-iphonesimulator/Shh.app"
            ;;
        unavailable:*)
            echo "Error: simulator $target is unavailable; choose an available simulator or use a physical-device UDID" >&2
            exit 1
            ;;
        *)
            command -v devicectl >/dev/null 2>&1 || { echo "Error: devicectl is required for physical-device deployment" >&2; exit 1; }
            xcrun devicectl device install app --device "$target" "{{ derived_data }}/Build/Products/Debug-iphoneos/Shh.app"
            ;;
    esac

# Convenience form for a specific simulator or physical device (UDID, CoreDevice ID, or name).
deploy-device target:
    #!/usr/bin/env bash
    set -euo pipefail
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    query="{{ target }}"
    query="${query#udid=}"
    query="${query#target=}"
    devicectl_json=""
    cleanup() { [[ -n "$devicectl_json" ]] && rm -f "$devicectl_json"; }
    trap cleanup EXIT
    if xcrun --find devicectl >/dev/null 2>&1; then
        devicectl_json=$(mktemp)
        xcrun devicectl list devices --timeout 5 --json-output "$devicectl_json" >/dev/null 2>&1 || {
            rm -f "$devicectl_json"
            devicectl_json=""
        }
    fi
    simctl_json=$(xcrun simctl list devices available -j 2>/dev/null || echo '{}')
    resolved=$(QUERY="$query" DEVICECTL_JSON="$devicectl_json" SIMCTL_JSON="$simctl_json" python3 - <<'PY'
    import json, os, sys

    query = os.environ["QUERY"]
    devices = []
    seen = set()

    def add(udid, name, identifiers=()):
        if not udid or udid in seen:
            return
        seen.add(udid)
        devices.append((udid, name or "", set(i for i in (udid, *identifiers) if i)))

    devicectl_path = os.environ.get("DEVICECTL_JSON") or ""
    if devicectl_path:
        with open(devicectl_path) as f:
            for d in json.load(f).get("result", {}).get("devices", []):
                hw = d.get("hardwareProperties") or {}
                dp = d.get("deviceProperties") or {}
                add(hw.get("udid"), dp.get("name"), (d.get("identifier"),))

    for ds in json.loads(os.environ.get("SIMCTL_JSON") or "{}").get("devices", {}).values():
        for d in ds:
            if d.get("isAvailable", True):
                add(d.get("udid"), d.get("name"))

    id_matches = [udid for udid, _, ids in devices if query in ids]
    if len(id_matches) == 1:
        print(id_matches[0])
        sys.exit(0)

    name_matches = [(udid, name) for udid, name, _ in devices if name == query]
    if len(name_matches) == 1:
        print(name_matches[0][0])
        sys.exit(0)
    if len(name_matches) > 1:
        choices = ", ".join(f"{name} ({udid})" for udid, name in name_matches)
        print(f"Error: ambiguous device name '{query}'; matching devices: {choices}", file=sys.stderr)
        sys.exit(2)

    print(f"Error: no available simulator or device matched '{query}' (run `just devices`)", file=sys.stderr)
    sys.exit(1)
    PY
    )
    just deploy custom "$resolved"

# Launch the already-installed app on exactly one selected device.
launch device="iphone" udid="" *args:
    #!/usr/bin/env bash
    {{ sim_helpers }}
    udid="{{ udid }}"; udid="${udid#udid=}"
    extra_flags=()
    if [[ "$udid" == args=* ]]; then
        extra_flags+=("${udid#args=}")
        udid=""
    elif [[ "$udid" == --* ]]; then
        extra_flags+=("$udid")
        udid=""
    fi
    for f in {{ args }}; do
        f="${f#args=}"
        extra_flags+=("$f")
    done
    resolve_target "{{ device }}" "$udid" "{{ iphone_udid }}" "{{ ipad_udid }}" || exit $?
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    simulator_state=$(simulator_status "$target" || true)
    if [[ -n "$simulator_state" ]]; then
        xcrun simctl launch "$target" "{{ bundle_id }}" ${extra_flags[@]+"${extra_flags[@]}"}
    else
        xcrun devicectl device process launch --device "$target" "{{ bundle_id }}" ${extra_flags[@]+"${extra_flags[@]}"}
    fi

# Terminate only Shh on the selected simulator; physical-device stop is unsupported.
stop device="iphone" udid="":
    #!/usr/bin/env bash
    {{ sim_helpers }}
    resolve_target "{{ device }}" "{{ udid }}" "{{ iphone_udid }}" "{{ ipad_udid }}" || exit $?
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    xcrun simctl terminate "$target" "{{ bundle_id }}" 2>/dev/null || echo "{{ bundle_id }} was not running"

# Stream Shh logs from one simulator into tmp/e2e; use seconds=0 for Ctrl-C streaming.
logs device="iphone" seconds="0" udid="":
    #!/usr/bin/env bash
    {{ sim_helpers }}
    resolve_target "{{ device }}" "{{ udid }}" "{{ iphone_udid }}" "{{ ipad_udid }}" || exit $?
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    mkdir -p tmp/e2e
    seconds="{{ seconds }}"; seconds="${seconds#seconds=}"
    output="tmp/e2e/$(date -u +%Y%m%dT%H%M%SZ)-$device-app-$$.log"
    stream_cmd=(xcrun simctl spawn "$target" log stream --style compact --predicate 'process == "Shh"')
    if [[ "$seconds" == "0" ]]; then
        "${stream_cmd[@]}" 2>&1 | tee "$output"
    else
        (
            "${stream_cmd[@]}" >"$output" 2>&1 &
            pid=$!
            sleep "$seconds"
            kill "$pid" 2>/dev/null || true
            wait "$pid" 2>/dev/null || true
        )
        cat "$output"
    fi
    echo "Application log: $output"

# Capture a screenshot without erasing simulator data or overwriting prior evidence.
screenshot device="iphone" name="launch" udid="":
    #!/usr/bin/env bash
    {{ sim_helpers }}
    name="{{ name }}"; name="${name#name=}"
    resolve_target "{{ device }}" "{{ udid }}" "{{ iphone_udid }}" "{{ ipad_udid }}" || exit $?
    export DEVELOPER_DIR="{{ xcode_developer_dir }}"
    mkdir -p tmp/e2e
    output="tmp/e2e/$(date -u +%Y%m%dT%H%M%SZ)-$device-$name-$$.png"
    xcrun simctl io "$target" screenshot "$output"
    echo "Screenshot: $output"

# Remove only the selected regenerable DerivedData directory.
clean:
    #!/usr/bin/env bash
    case "{{ derived_data }}" in
        "$PWD"/build/*|build/*|"$PWD"/tmp/e2e/*|tmp/e2e/*) ;;
        *) echo "Error: refusing to clean outside build/ or tmp/e2e/: {{ derived_data }}" >&2; exit 2 ;;
    esac
    rm -rf -- "{{ derived_data }}"
    echo "Removed regenerable build products: {{ derived_data }}"
