#!/usr/bin/env bash
set -euo pipefail

if [[ $(uname -s) != Linux || $EUID -ne 0 ]]; then
    echo "Run on the Linux bridge board as root." >&2
    exit 2
fi

root=/sys/kernel/config/usb_gadget
gadget=$root/airmai_cabinet
function=$gadget/functions/midi.cabinet
config=$gadget/configs/c.1

stop() {
    [[ -d $gadget ]] || return 0
    if [[ -n $(<"$gadget/UDC") ]]; then printf '\n' > "$gadget/UDC"; fi
    rm -f "$config/midi.cabinet"
    for dir in "$function" "$config/strings/0x409" "$config" "$gadget/strings/0x409" "$gadget"; do
        if [[ -d $dir ]]; then rmdir "$dir"; fi
    done
}

case "${1:-}" in
stop)
    stop
    ;;
start)
    if [[ $# -ne 4 || ! $2 =~ ^0[xX][[:xdigit:]]{4}$ || ! $3 =~ ^0[xX][[:xdigit:]]{4}$ ||
          ! $4 =~ ^[a-zA-Z0-9-]{1,24}$ ]]; then
        echo "Usage: $0 start USB_VID USB_PID SERIAL (IDs: 0xNNNN)" >&2
        exit 2
    fi
    modprobe libcomposite
    modprobe usb_f_midi
    if [[ ! -d $root ]]; then
        echo "Mount configfs and enable a USB device controller first." >&2
        exit 2
    fi
    if [[ -e $gadget ]]; then
        echo "Our gadget already exists. Stop it before replacing it." >&2
        exit 2
    fi
    shopt -s nullglob
    udcs=(/sys/class/udc/*)
    if [[ ${#udcs[@]} -ne 1 ]]; then
        echo "Expected exactly one USB device controller." >&2
        exit 2
    fi
    for binding in "$root"/*/UDC; do
        if [[ -n $(<"$binding") ]]; then
            echo "Another USB gadget is already bound. Leave it in place." >&2
            exit 2
        fi
    done
    mkdir "$gadget"
    trap 'stop || true' ERR
    printf '%s\n' "$2" > "$gadget/idVendor"
    printf '%s\n' "$3" > "$gadget/idProduct"
    mkdir "$gadget/strings/0x409" "$config" "$config/strings/0x409" "$function"
    printf 'Airmai\n' > "$gadget/strings/0x409/manufacturer"
    printf 'Airmai Cabinet\n' > "$gadget/strings/0x409/product"
    printf '%s\n' "$4" > "$gadget/strings/0x409/serialnumber"
    printf 'Cabinet USB MIDI\n' > "$config/strings/0x409/configuration"
    printf '0xc0\n' > "$config/bmAttributes"
    printf '0\n' > "$config/MaxPower"
    printf 'AirmaiCabinet\n' > "$function/id"
    printf '1\n' > "$function/in_ports"
    printf '1\n' > "$function/out_ports"
    ln -s "$function" "$config/midi.cabinet"
    printf '%s\n' "${udcs[0]##*/}" > "$gadget/UDC"
    trap - ERR
    echo "USB MIDI gadget bound. Start bridge.py on this board."
    ;;
*)
    echo "Usage: $0 start USB_VID USB_PID SERIAL | stop" >&2
    exit 2
    ;;
esac
