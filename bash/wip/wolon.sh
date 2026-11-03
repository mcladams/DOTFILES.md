#! /bin/bash

ethifs=$(ip -br link | egrep -e '^e' | awk '{ print $1 }')
for enp in $ethifs; do
    enpmac=$(ip -br link | grep \^$enp | awk '{ print $3 }')
    if [ "$(ethtool $enp | egrep -e '^[[:space:]]*Wake-on' | awk '{ print $2 }' )" = "g" ]; then
        echo "Wake-on magic-packet (g) already activated for $enp at $enpmac"
        continue
    fi
    wolsup=$(ethtool $enp | grep -e 'Supports Wake-on' | awk '{ print $3 }' )
    if [[ $wolsup = *g* ]]; then
        ethtool -s $enp wol g
        printf "[Match]\nMACAddress=$enpmac\n\n[Link]\nNamePolicy=kernel database \
onboard slot path\nMACAddressPolicy=persistent\nWakeOnLan=magic\n"} \
>> /etc/systemd/network/50-wired-wolon.link
        echo "WOL-g activated and added to /etc/systemd/network/50-wired.link"
    else
        echo "Interface $enp at $enpmac does not support wake-on-lan"
    fi
done


wol() {
    #definition of MAC addresses
    pve10_tower="50:e5:49:e9:04:66"
    pve20_arrow="e0:69:95:3b:c4:3e"
    pve30_a515="98:28:a6:1a:90:7a"
    pve40_pb470="dc:4a:3e:f0:1e:af"
    pve50_gamer="d8:50:e6:57:a3:51"

    echo "Which PC to wake?"
    echo "  1) pve10-tower    $pve10_tower    192.168.20.10"
    echo "  2) pve20-arrow    $pve20_arrow    192.168.20.20"
    echo "  3) pve30-a515     $pve30_a515     192.168.20.30"
    echo "  4) pve40-pb470    $pve40_pb470    192.168.20.40"
    echo "  5) pve50-gamer    $pve50_gamer    192.168.20.50"
    echo "  6) oldpro"
    echo "  7) dellbox"
    read -n1 input1
    case $input1 in
        (1) /usr/bin/wakeonlan $pve10_tower ;;
        (2) /usr/bin/wakeonlan $pve20_arrow ;;
        (3) /usr/bin/wakeonlan $pve30_a515 ;;
        (4) /usr/bin/wakeonlan $pve40_pb470 ;;
        (5) /usr/bin/wakeonlan $pve50_gamer ;;
        (Q|q) break ;;
    esac
}
