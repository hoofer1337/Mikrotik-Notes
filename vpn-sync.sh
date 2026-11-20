#!/bin/sh
set -eu

LIST=/tmp/vpnList.sync
TABLE=101
# name interface awg or cfg name
DEV=awgUSA

case "$1" in
    begin)
        : > "$LIST"
        ;;

    add)
        shift
        for prefix do
            case "$prefix" in
                */*) ;;
                *) prefix="$prefix/32" ;;
            esac

            [ "$prefix" != "0.0.0.0/0" ]
            printf '%s\n' "$prefix"
        done >> "$LIST"
        ;;

    apply)
        [ "$(wc -l < "$LIST")" -eq "$2" ]

        sort -u "$LIST" > "$LIST.sorted"
        ip link show dev "$DEV" > /dev/null

        while read -r prefix; do
            ip -4 route replace "$prefix" \
                dev "$DEV" table "$TABLE"
        done < "$LIST.sorted"

        ip -4 route show table "$TABLE" dev "$DEV" \
            2>/dev/null | awk '{print $1}' |
        while read -r prefix; do
            case "$prefix" in
                default) prefix="0.0.0.0/0" ;;
                */*) ;;
                *) prefix="$prefix/32" ;;
            esac

            if ! grep -Fxq "$prefix" "$LIST.sorted"; then
                ip -4 route del "$prefix" \
                    dev "$DEV" table "$TABLE"
            fi
        done

        echo "VPN routes synchronized"
        ;;
esac