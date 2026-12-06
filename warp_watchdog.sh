#!/bin/sh

if [ "$1" != "noclear" ]; then clear; fi

echo ""
echo "Устанавливается WARP watchdog (быстрая смена адреса WARP при обрыве)"
echo ""

BASE_URL="https://raw.githubusercontent.com/bogoslavskiy/zbautoconf/refs/heads/main/warp-watchdog"

if ! command -v rrws >/dev/null 2>&1; then
	echo "✗ Нужен RR-WARP-Scanner (rrws), он ставится вместе с zbautoconf — пропускаем"
	exit 1
fi

# /tmp/warp-watchdog занят работающим watchdog, скачиваем в отдельную папку
DL=$(mktemp -d /tmp/wwd-install.XXXXXX)
for f in warp-watchdog warp-watchdog.init; do
	wget -qO "$DL/$f" "$BASE_URL/$f" && [ -s "$DL/$f" ] || {
		echo "✗ Не удалось скачать $f — пропускаем"
		rm -rf "$DL"
		exit 1
	}
done
mv "$DL/warp-watchdog" /usr/bin/warp-watchdog
mv "$DL/warp-watchdog.init" /etc/init.d/warp-watchdog
rm -rf "$DL"
chmod +x /usr/bin/warp-watchdog /etc/init.d/warp-watchdog

grep -qxF /usr/bin/warp-watchdog /etc/sysupgrade.conf 2>/dev/null || {
	echo /usr/bin/warp-watchdog >> /etc/sysupgrade.conf
	echo /etc/init.d/warp-watchdog >> /etc/sysupgrade.conf
	echo /etc/warp-watchdog/ >> /etc/sysupgrade.conf
}

# Spare WARP tunnels (awg11, awg12) in the ZeroBlock sections that use awg10: when one
# tunnel breaks, the watchdog moves traffic to a working spare at once and repairs the
# broken one in the background. "nospares" skips this.
SPARES="awg11 awg12"
CONF=/etc/warp-watchdog

net24() { echo "${1%:*}" | cut -d. -f1-3; }

setup_spares() {
	if ! uci -q get network.awg10 >/dev/null; then
		echo "✗ No awg10 tunnel yet: spare tunnels skipped (run this again once WARP works)"
		return 1
	fi
	mkdir -p "$CONF"
	acct=$CONF/spare.json
	if [ ! -s "$acct" ]; then
		echo "→ Registering a WARP account for the spare tunnels..."
		rrws register -a "$acct" >/dev/null 2>&1 ||
			rrws register -x http://127.0.0.2:19999 -a "$acct" >/dev/null 2>&1
	fi
	if [ ! -s "$acct" ]; then
		# one account carries several tunnels at once (tested 2026-12-06)
		acct=$CONF/account.json
		[ -s "$acct" ] || rrws register -a "$acct" >/dev/null 2>&1 ||
			rrws register -x http://127.0.0.2:19999 -a "$acct" >/dev/null 2>&1
	fi
	key=$(jsonfilter -i "$acct" -e '@.private_key' 2>/dev/null)
	peer=$(jsonfilter -i "$acct" -e '@.peer_public_key' 2>/dev/null)
	addr=$(jsonfilter -i "$acct" -e '@.ipv4' 2>/dev/null)
	if [ -z "$key" ] || [ -z "$peer" ] || [ -z "$addr" ]; then
		echo "✗ Could not register a WARP account: spare tunnels skipped"
		return 1
	fi

	# each tunnel on its own /24: known-good endpoints first, then a few defaults
	used=" $(net24 "$(uci -q get network.@amneziawg_awg10[0].endpoint_host):0") "
	eps=""
	for e in $(cat "$CONF/good" 2>/dev/null) 162.159.192.6:2408 8.47.69.102:2408 188.114.97.10:2408 8.6.112.87:2408; do
		n=$(net24 "$e")
		case "$used" in *" $n "*) continue ;; esac
		used="$used$n "
		eps="$eps $e"
	done
	set -- $eps

	for s in $SPARES; do
		ep=$1; shift
		if uci -q get network.$s >/dev/null; then
			echo "✓ Spare tunnel $s already exists"
			continue
		fi
		uci set network.$s=interface
		uci set network.$s.proto=amneziawg
		uci set network.$s.private_key="$key"
		uci add_list network.$s.addresses="$addr"
		uci set network.$s.mtu="$(uci -q get network.awg10.mtu || echo 1280)"
		uci set network.$s.nohostroute=1
		# same AmneziaWG obfuscation as awg10, it is what gets through this provider
		uci show network.awg10 | grep '^network\.awg10\.awg_' | while IFS= read -r line; do
			opt=${line#network.awg10.}; opt=${opt%%=*}
			uci set network.$s.$opt="$(uci -q get network.awg10.$opt)"
		done
		sec=$(uci add network amneziawg_$s)
		uci set network.$sec.description="warp-watchdog spare"
		uci set network.$sec.public_key="$peer"
		uci set network.$sec.endpoint_host="${ep%:*}"
		uci set network.$sec.endpoint_port="${ep##*:}"
		uci set network.$sec.persistent_keepalive=25
		uci add_list network.$sec.allowed_ips=0.0.0.0/0
		uci add_list network.$sec.allowed_ips=::/0
		uci set network.$sec.route_allowed_ips=0
		echo "✓ Spare tunnel $s created ($ep)"
	done

	# same firewall zone as awg10 (masquerade, output allowed)
	zone=$(uci show firewall | sed -n "s/^firewall\.\([^.]*\)\.network=.*'awg10'.*/\1/p" | head -n1)
	if [ -n "$zone" ]; then
		for s in $SPARES; do
			uci -q get firewall.$zone.network | grep -qw "$s" || uci add_list firewall.$zone.network=$s
		done
	else
		echo "✗ No firewall zone with awg10 found: spares added without one"
	fi

	# every ZeroBlock section that goes through awg10 gets the spares behind a selector
	# the watchdog switches; switching cuts the old connections so apps reconnect at once
	cp /etc/config/zeroblock /tmp/zeroblock.before-spares
	for sec in $(uci show zeroblock | sed -n "s/^zeroblock\.\([^.]*\)\.interface='awg10'$/\1/p"); do
		uci set zeroblock.$sec.extra_vpn_interfaces_enabled=1
		uci -q delete zeroblock.$sec.extra_vpn_interfaces
		for s in $SPARES; do uci add_list zeroblock.$sec.extra_vpn_interfaces=$s; done
		uci set zeroblock.$sec.only_selector=1
		uci set zeroblock.$sec.interrupt_exist_connections=1
		echo "✓ ZeroBlock section $sec: spare tunnels added"
	done

	uci commit network
	uci commit firewall
	uci commit zeroblock
	if ! zeroblock check >/dev/null 2>&1; then
		echo "✗ ZeroBlock rejected the new settings: put back as they were, spares not used"
		cp /tmp/zeroblock.before-spares /etc/config/zeroblock
		rm -f "$CONF/spares"
		return 1
	fi
	echo "$SPARES" > "$CONF/spares"
	for s in $SPARES; do ifup $s; done
	/etc/init.d/firewall reload >/dev/null 2>&1
	# ZeroBlock's rebuild fails while its DNS is not ready yet: check that the spares really
	# are in its selectors, reload again if not (the watchdog keeps checking this later too)
	first=${SPARES%% *}
	for try in 1 2 3; do
		/etc/init.d/zeroblock reload >/dev/null 2>&1
		echo -n "→ Waiting for ZeroBlock to load the spare tunnels"
		for i in $(seq 1 24); do
			sleep 5; echo -n "."
			curl -s -m 3 http://127.0.0.1:9090/proxies 2>/dev/null | grep -q -- "-vpn-$first\"" && break 2
		done
		echo ""
	done
	echo ""
	if curl -s -m 3 http://127.0.0.1:9090/proxies 2>/dev/null | grep -q -- "-vpn-$first\""; then
		echo "✓ Spare WARP tunnels: $SPARES (loaded in ZeroBlock)"
	else
		echo "✗ ZeroBlock has not loaded the spare tunnels yet: the watchdog will reload it"
	fi
}

if [ "$1" = nospares ] || [ "$2" = nospares ]; then
	rm -f "$CONF/spares"
else
	setup_spares
fi

/etc/init.d/warp-watchdog enable
/etc/init.d/warp-watchdog restart
echo "✓ WARP watchdog запущен. Состояние: warp-watchdog status"
echo "=== КОНЕЦ! ==="
echo ""
