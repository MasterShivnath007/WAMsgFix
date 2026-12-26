#!/bin/sh
TRIG=/var/mobile/Containers/Shared/AppGroup/69D6DF40-B433-4B79-84BD-3A2384B3BB92/wamsgfix_restart_request
LOG=/var/log/wamsgfix-restart.log
echo "$(date) trigger-start" >> "$LOG"
rm -f "$TRIG"
/usr/bin/killall -9 WhatsApp 2>/dev/null
/usr/bin/killall -9 ServiceExtension 2>/dev/null
sleep 2
/usr/bin/uiopen --bundleid net.whatsapp.WhatsApp >> "$LOG" 2>&1
echo "$(date) relaunched rc=$?" >> "$LOG"
