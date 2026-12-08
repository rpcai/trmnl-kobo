#!/bin/sh

# Every trmnlloop.sh run is its own process, so the backoff state lives in /tmp,
# which survives suspend to memory
LAST_REFRESH_FILE=/tmp/trmnl_last_refresh
FAILURE_COUNT_FILE=/tmp/trmnl_failures
FIRST_RETRY_DELAY=60
DEFAULT_REFRESH=900
MAX_SUSPEND_ATTEMPTS=5
# set by trmnl.sh, which owns the watcher that writes it
STOP_FLAG=${TRMNL_STOP_FLAG:-/tmp/trmnl_stop}
# dropped by the same watcher on a short power tap, which also wakes the device
TAP_FLAG=${TRMNL_TAP_FLAG:-/tmp/trmnl_tap}

# Echo $1 if it is a positive integer, $2 otherwise
SaneSeconds() {
    case "$1" in
        '' | *[!0-9]* | 0) echo "$2" ;;
        *) echo "$1" ;;
    esac
}

# Log $1 and flush it to flash. The log lives on the onboard storage, so a line
# only survives a lock-up and the hard reset after it if it was synced, and the
# steps worth knowing the last of are the ones that wedge.
Mark() {
    ./scripts/log.sh "$1" "${2:-DEBUG}"
    sync
}

# Stop whatever is still bringing the wifi up, and wait until it has let go of
# the module. RestoreWifi runs in the background, and killing only its wrapper
# leaves enable-wifi.sh mid-insmod and dhcpcd waiting for a lease. Tearing the
# wifi down underneath them rmmods a module that is still loading, which is a
# good way to hang the kernel (c.f. the comment in disable-wifi.sh).
StopWifiBringup() {
    # parents first, so nothing starts a next step behind our back
    for name in restore-wifi-async.sh enable-wifi.sh force-wifi-connection.sh obtain-ip.sh; do
        pkill -f "$name"
    done

    # what they were running keeps going on its own, let it finish
    waited=0
    while pkill -0 -x insmod || pkill -0 -x rmmod || pkill -0 -f ntx_io.lua; do
        if [ $waited -ge 40 ]; then # 10s
            ./scripts/log.sh "wifi module load still in progress after 10s, tearing down anyway" "WARN"
            break
        fi
        usleep 250000
        waited=$((waited + 1))
    done
    if [ $waited -gt 0 ]; then
        ./scripts/log.sh "waited $((waited / 4))s for the wifi bring-up to let go" "DEBUG"
    fi
}

# One suspend attempt, for $1 seconds
SuspendOnce() {
    suspend_seconds=$1

    ./scripts/log.sh "Enable suspend state" "DEBUG"
    echo 1 >/sys/power/state-extended >>/tmp/debug.log 2>&1
    if [ $? -eq 0 ]; then
        ./scripts/log.sh "Enabled suspend state ok" "DEBUG"
    else
        ./scripts/log.sh "Enable suspend state failed" "WARN"
    fi

    Mark "Setting up rtcwake alarm" "DEBUG"

    # Record the start time
    start_time=$(date +%s)
    ./bin/busybox_kobo rtcwake -a -s $suspend_seconds -m mem >>/tmp/debug.log 2>&1
    if [ $? -eq 0 ]; then
        ./scripts/log.sh "rtcwake ok"
    else
        ./scripts/log.sh "rtcwake failed, will try secondary suspend to memory next" "WARN"
    fi

    Mark "back from rtcwake" "DEBUG"

    # Calculate the elapsed time
    elapsed_time_in_rtcwake=$(($(date +%s) - start_time))

    # Check if the elapsed time is greater than 10 seconds
    if [ "$elapsed_time_in_rtcwake" -gt 10 ]; then
        ./scripts/log.sh "rtcwake took more than 10 seconds, skipping suspend to mem in power state" "WARN"
    else
        ./scripts/log.sh  "rtcwake took ${elapsed_time_in_rtcwake}, writing suspend to mem in power state" "DEBUG"
        # rtcwake turns the alarm back off when it resumes, so the suspend below
        # would have no wakeup source at all and only stir on an outside event
        echo 0 >/sys/class/rtc/rtc0/wakealarm 2>>/tmp/debug.log
        echo "+${suspend_seconds}" >/sys/class/rtc/rtc0/wakealarm 2>>/tmp/debug.log
        wakealarm=$(cat /sys/class/rtc/rtc0/wakealarm 2>/dev/null)
        if [ -n "$wakealarm" ] && [ "$wakealarm" != "0" ]; then
            ./scripts/log.sh "wakealarm armed for ${suspend_seconds}s (at ${wakealarm})" "DEBUG"
        else
            ./scripts/log.sh "could not arm wakealarm, suspend has no timer" "WARN"
        fi
        ./scripts/ledToggle.sh 0  >>/tmp/debug.log 2>&1
        sleep 1s
        sync
        sleep 2s
        Mark "writing mem to power state" "DEBUG"
        echo mem >/sys/power/state
        if [ $? -eq 0 ]; then
            ./scripts/log.sh "Suspend to mem ok" "DEBUG"
        else
            ./scripts/log.sh "Suspend to mem failed" "DEBUG"
        fi

        ./scripts/log.sh "Disable suspend state" "DEBUG"
        echo 0 >/sys/power/state-extended >>/tmp/debug.log 2>&1
        if [ $? -eq 0 ]; then
            ./scripts/log.sh "Disabled suspend state ok" "DEBUG"
        else
            ./scripts/log.sh "Disable suspend state failed" "WARN"
        fi
    fi
}

# Wait up to $1 seconds for the stop or tap flag. The key events are read by the
# watcher once it thaws, so they land a moment after we do, not before.
WaitForKeyFlag() {
    ticks=$(($1 * 4))
    while [ $ticks -gt 0 ]; do
        if [ -e "$STOP_FLAG" ] || [ -e "$TAP_FLAG" ]; then
            return 0
        fi
        usleep 250000
        ticks=$((ticks - 1))
    done
    return 1
}

# Shut the wifi down and stay suspended for $1 seconds. A suspend can come back
# early, from a stray wakeup source rather than our alarm, and simply carrying on
# would spend a whole wifi-and-fetch iteration well before the refresh is due, so
# serve out the remaining time instead. Bounded, so something waking us
# constantly cannot trap us here.
SuspendFor() {
    total_seconds=$1

    # A RestoreWifi still in its wpa wait would otherwise thaw after the suspend
    # and tear down the wifi the next iteration just brought up. And it must be
    # fully stopped before the teardown below, not racing it.
    Mark "stopping wifi bring-up" "DEBUG"
    StopWifiBringup

    Mark "disabling wifi" "DEBUG"
    ./scripts/disable-wifi.sh >>/tmp/debug.log 2>&1
    Mark "wifi disabled" "DEBUG"
    # Nothing reaches the server with the radio off and each attempt blocks for
    # the connect timeout, so stop trying. The next iteration is a new process
    # and picks the configured level back up.
    export log_to_server="NONE"

    ./scripts/log.sh "Should sleep for ${total_seconds}" "DEBUG"
    sleep 5s

    deadline=$(($(date +%s) + total_seconds))
    attempt=0
    while :; do
        # Serving out the sleep must not outrank the stop button, or a press
        # would not be noticed until the whole refresh had been slept away
        if [ -e "$STOP_FLAG" ]; then
            ./scripts/log.sh "Stop requested, ending the sleep early" "DEBUG"
            break
        fi
        # A tap on the power button is somebody asking for the current dashboard
        # now. Consume it, and return so the next iteration fetches.
        if [ -e "$TAP_FLAG" ]; then
            rm -f "$TAP_FLAG"
            ./scripts/log.sh "Power tap, ending the sleep early to refresh" "DEBUG"
            break
        fi

        remaining=$((deadline - $(date +%s)))
        # close enough, another suspend would cost more than it saves
        [ $remaining -le 10 ] && break

        attempt=$((attempt + 1))
        if [ $attempt -gt $MAX_SUSPEND_ATTEMPTS ]; then
            ./scripts/log.sh "still ${remaining}s short after ${MAX_SUSPEND_ATTEMPTS} suspends, carrying on" "WARN"
            break
        fi

        SuspendOnce $remaining

        # Coming back early is usually someone pressing power. Stay up long
        # enough to tell a tap (refresh now) from a hold (stop) from a stray
        # wakeup (back to sleep), which the flags above sort out on the next lap.
        if [ $((deadline - $(date +%s))) -gt 10 ]; then
            ./scripts/log.sh "woken early, waiting briefly for a power tap or hold" "WARN"
            WaitForKeyFlag 5
        fi
    done
}

# Run screen command $2... described as $1, killed if it has not returned within
# DRAW_TIMEOUT seconds, so a draw that never comes back costs one iteration
# rather than the loop. A process stuck inside the kernel cannot be killed, so
# the synced line before it is what shows where a lock-up happened.
# (busybox 1.17 timeout takes the seconds as -t)
DRAW_TIMEOUT=20
Draw() {
    what=$1
    shift
    Mark "drawing ${what}" "DEBUG"
    ./bin/busybox_kobo timeout -t $DRAW_TIMEOUT -s KILL "$@" >>/tmp/debug.log 2>&1
    draw_status=$?
    if [ $draw_status -eq 137 ]; then
        Mark "drawing ${what} did not finish within ${DRAW_TIMEOUT}s, killed it" "WARN"
    elif [ $draw_status -ne 0 ]; then
        ./scripts/log.sh "drawing ${what} failed (${draw_status})" "WARN"
    fi
}

function ErrorOnCurl(){
    if [ "$trmnl_loop_ignore_curl_errors" = "true" ]; then
        ./scripts/log.sh "Ignoring curl error as per configuration"
        return
    fi

    # Drawn in the screen's current rotation. Switching the framebuffer to
    # landscape and full-flashing straight after is what this path used to do,
    # and is where a Clara HD locked up with the old dashboard still showing
    # (2026-11-29). The dashboard path never switches, so turn the image itself
    # the way the dashboard is turned instead.
    error_image=./bin/error.png
    if [ "$trmnl_image_rotate" -ne 0 ]; then
        if convert ./bin/error.png -rotate "$trmnl_image_rotate" /tmp/trmnl_error.png >>/tmp/debug.log 2>&1; then
            error_image=/tmp/trmnl_error.png
        else
            ./scripts/log.sh "Could not rotate the error image, showing it unrotated" "WARN"
        fi
    fi
    Draw "error image" ./bin/fbink/fbink -q -g file=${error_image},valign=CENTER,halign=CENTER,h=-2,w=0 -c -f
    Draw "error message" ./bin/fbink/fbink -m -y 5 "Retrieve TRMNL Display info failed ($curl_status)"

    failures=$(cat "$FAILURE_COUNT_FILE" 2>/dev/null)
    failures=$(($(SaneSeconds "$failures" 0) + 1))
    echo "$failures" >"$FAILURE_COUNT_FILE"

    if [ $failures -eq 1 ]; then
        # One quick retry, the network is often back within the minute
        retry_in=$FIRST_RETRY_DELAY
    else
        # Still down, settle back to whatever rate the server last asked for,
        # but no longer than the default. The last rate is often the overnight
        # sleep, and a wifi miss on the morning wake then slept the error screen
        # for another 9.3h (2026-12-05 and 2026-12-07 on the Clara HD).
        retry_in=$(SaneSeconds "$(cat "$LAST_REFRESH_FILE" 2>/dev/null)" $DEFAULT_REFRESH)
        [ "$retry_in" -gt $DEFAULT_REFRESH ] && retry_in=$DEFAULT_REFRESH
    fi

    ./scripts/log.sh "Failure ${failures}, suspending for ${retry_in}s" "WARN"
    SuspendFor $retry_in
}


# Whatever tapped us awake is being served by this very iteration, so it must not
# queue up a second one.
rm -f "$TAP_FLAG"

./scripts/ledToggle.sh 8 >>/tmp/debug.log 2>&1

./scripts/log.sh "enable wifi" "DEBUG"
./scripts/enable-wifi.sh >>/tmp/debug.log 2>&1

./scripts/log.sh "restore wifi" "DEBUG"
./scripts/restore-wifi-async.sh >>/tmp/debug.log 2>&1

# restore-wifi-async.sh connects in the background: wait for the IP instead of a
# fixed sleep, so the radio is powered back down sooner. ConnectedGracePeriod
# stretches the budget for slow connections.
# NOTE: with IgnoreCurlErrors, a failed iteration leaves the wifi up, so this returns
#       at once on the previous lease, which release-ip.sh is about to drop. That
#       curl likely fails too, and the iteration after it connects normally.
grace=$trmnl_loop_connected_grace_period
case "$grace" in # "null" if missing from config.json
    '' | *[!0-9]*) grace=0 ;;
esac
if ! ./scripts/wait-for-ip.sh $((8 + grace)) >>/tmp/debug.log 2>&1; then
    # Where the bring-up got to: SCANNING/ASSOCIATING means the AP was slow to
    # answer (more ConnectedGracePeriod helps), COMPLETED means DHCP was slow,
    # DISCONNECTED/INACTIVE means it was never going to connect.
    wpa_state=$(wpa_cli status 2>/dev/null | sed -n 's/^wpa_state=//p')
    ./scripts/log.sh "No IP obtained (wpa_state=${wpa_state:-unknown}), trying to reach TRMNL anyway" "WARN"
fi


# Check if the battery directory exists
# (exported so logToServer.sh, which runs as a grandchild, can report it too)
export batteryCapacity
if [ -d /sys/class/power_supply/bd71827_bat ]; then
  # Set variables from the third possible path
  batteryCapacity=$(cat /sys/class/power_supply/bd71827_bat/capacity)
  batteryStatus=$(cat /sys/class/power_supply/bd71827_bat/status)
elif [ -d /sys/class/power_supply/mc13892_bat ]; then
  # Set variables from the second possible path
  batteryCapacity=$(cat /sys/class/power_supply/mc13892_bat/capacity)
  batteryStatus=$(cat /sys/class/power_supply/mc13892_bat/status)
elif [ -d /sys/class/power_supply/battery ]; then
  # Set variables from the first possible path
  batteryCapacity=$(cat /sys/class/power_supply/battery/capacity)
  batteryStatus=$(cat /sys/class/power_supply/battery/status)
else
  # Handle the case where neither directory is found
  batteryCapacity=50
  batteryStatus="N/A"
  ./scripts/log.sh "Error: Could not find battery information." "DEBUG"
fi

# Battery-Charging is a 0/1 boolean. power_supply status is one of Charging,
# Discharging, Not charging, Full or Unknown, so only the first one counts.
case "$batteryStatus" in
    Charging) batteryCharging=1 ;;
    *) batteryCharging=0 ;;
esac

# Inker reads only Battery-Voltage, so keep sending a voltage guessed from the
# percentage (3.00 V = 0 %, 4.195 V = 100 %) next to Percent-Charged
export trmnl_fake_voltage
voltage_mv=$(( batteryCapacity * 1195 / 100 + 3000 ))
trmnl_fake_voltage="${voltage_mv%???}.${voltage_mv#?}"

./scripts/log.sh "Battery capacity: ${batteryCapacity}% - Status: ${batteryStatus} - Voltage for API: ${trmnl_fake_voltage}V" "DEBUG"

# get signal quality
# (exported so logToServer.sh, which runs as a grandchild, can report it too)
export rssi
rssi=$(./scripts/getrssi.sh)

# --fail so an HTTP error is not parsed as a payload, and time limits so a
# stalled server cannot hold the radio on indefinitely. A curl that fails
# before writing leaves the last response in place, which would then be
# logged (and parsed) as if it were this one's.
rm -f /tmp/trmnl.json
curl "${trmnl_apiurl}/display" -L --fail --connect-timeout 15 --max-time 30 \
    -H "ID: $trmnl_id" \
    -H "Access-Token: $trmnl_token" \
    -H "Percent-Charged: $batteryCapacity" \
    -H "Battery-Voltage: $trmnl_fake_voltage" \
    -H "Battery-Charging: $batteryCharging" \
    -H "RSSI: $rssi" \
    -H "FW-Version: ${trmnl_firmware_version}" \
    -o /tmp/trmnl.json >>/tmp/debug.log 2>&1
curl_status=$?

if [ -s /tmp/trmnl.json ]; then
    json_content=$(jq tojson /tmp/trmnl.json)
    json_content=${json_content:1:${#json_content}-2}
else
    json_content="no response"
fi
./scripts/log.sh "TRMNL api display returned $curl_status with ${json_content}" "DEBUG"
if [ $curl_status -ne 0 ]; then
    ErrorOnCurl
else
    image_url=$(jq -r '.image_url' /tmp/trmnl.json)
    # Longer ceiling than the display request, the image is much bigger
    curl -L --fail --connect-timeout 15 --max-time 60 \
        -o /tmp/trmnl.$trmnl_image_format "${image_url}" >>/tmp/debug.log 2>&1
    curl_status=$?
    ./scripts/log.sh "TRMNL fetch image from ${image_url} returned ${curl_status}" "DEBUG"
    if [ $curl_status -ne 0 ]; then
        ErrorOnCurl
    else
        # This panel has no hardware rotation of its own; a server intentionally
        # composing in the other orientation (e.g. a landscape dashboard design
        # on a portrait-only panel) needs the raster itself turned, not just
        # scaled to fit, or it displays as a small, sideways inset.
        if [ "$trmnl_image_rotate" -ne 0 ]; then
            convert /tmp/trmnl.$trmnl_image_format -rotate "$trmnl_image_rotate" /tmp/trmnl.$trmnl_image_format >>/tmp/debug.log 2>&1
            ./scripts/log.sh "Rotated image ${trmnl_image_rotate} degrees (convert exit $?)" "DEBUG"
        fi

        # With png image is already in portrait, no need to rotate, with bmp/legacy, rotation is needed, it here that we should support reverse orientation
        if [ "$trmnl_image_format" = "bmp" ]; then
            # Rotation -r 0 break BMP rendering, rotate it 180 more to go from portrait to landscape inverted
            ./bin/fbink/fbdepth -r 2 >>/tmp/debug.log 2>&1
        fi
        ./bin/fbink/fbink -g file=/tmp/trmnl.$trmnl_image_format,valign=CENTER,halign=CENTER,h=-2,w=0 -c -f >>/tmp/debug.log 2>&1
        fbink_status=$?
        image_bytes=$(wc -c < /tmp/trmnl.$trmnl_image_format 2>/dev/null)
        if [ $fbink_status -eq 0 ]; then
            ./scripts/log.sh "Displayed ${trmnl_image_format} image of ${image_bytes} bytes" "DEBUG"
        else
            ./scripts/log.sh "fbink failed on ${trmnl_image_format} image of ${image_bytes} bytes (${fbink_status})" "WARN"
        fi

        # rotate back to portrait mode
        ./bin/fbink/fbdepth -r -1 >>/tmp/debug.log 2>&1

        refresh_rate=$(SaneSeconds "$(jq -r '.refresh_rate' /tmp/trmnl.json)" $DEFAULT_REFRESH)
        echo "$refresh_rate" >"$LAST_REFRESH_FILE"
        rm -f "$FAILURE_COUNT_FILE"
        SuspendFor $refresh_rate
    fi
fi
