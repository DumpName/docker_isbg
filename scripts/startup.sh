#!/bin/bash

intervalSeconds=$(( INTERVAL_MINUTES * 60 ))

mkdir /root/currentState
source /usr/local/pythonVenv/bin/activate
if [ ! -f /root/currentState/startupDone ]; then
  mkdir -p /usr/share/lua/5.4/
  mv /root/imapfilter/dkjson.lua /usr/share/lua/5.4/
  mv /root/imapfilter/confLoader.lua /usr/share/lua/5.4/
  mv /root/imapfilter/imapfilterSettings.lua /usr/share/lua/5.4/
  if [ ! -d /var/lib/mailaccounts ]; then
    mkdir /var/lib/mailaccounts
  fi
  chown -R $USERNAME /var/lib/spamassassin
  su $USERNAME bash -c"
      cd ~$USERNAME
      mkdir -p .razor .spamassassin .pyzor"
  if [ ! -f /var/lib/spamassassin/.razor/identity ]; then
    su $USERNAME razor-admin -register -l
  fi
  su $USERNAME bash -c"
    cd ~$USERNAME
    razor-admin -discover
    razor-admin -create -conf=razor-agent.conf
    echo $PYZOR_SITE > .pyzor/servers
    chmod g-rx,o-rx .pyzor .pyzor/servers"
  echo 'OPTIONS="--allow-tell --create-prefs --max-children 5 --helper-home-dir=/var/lib/spamassassin --username=USERNAMETOUSE --syslog=stderr EXTRA_OPTIONS"' >> /etc/default/spamd
  sed -i "s/USERNAMETOUSE/$USERNAME/" /etc/default/spamd
  sed -i "s/EXTRA_OPTIONS/$EXTRA_OPTIONS/" /etc/default/spamd
  #Clear old lock files
  rm /var/lib/spamassassin/.cache/isbg/lock 2> /dev/null
  rm /var/lib/spamassassin/.spamassassin/bayes.lock* 2> /dev/null
  #Create user config file if not existing
#  touch /var/lib/spamassassin/.spamassassin/user_prefs
  touch /root/currentState/startupDone
fi
if [[ $LIST_FOLDERS == "true" ]] || [[ $LIST_FOLDERS == "only" ]]; then
    /usr/bin/imapfilter -c /root/imapfilter/listFolders.lua
    if [[ $LIST_FOLDERS == "only" ]]; then
      exit 0
    fi
fi


function learnSpam {
  touch /root/currentState/learningSpam
  echo "updating SpamAssassin rules"
  sa-update -v --refreshmirrors
  echo "reloading spamd to apply the updated rules"
  service spamd reload
  sleep 2
  /usr/bin/imapfilter -c /root/imapfilter/spamTrainer.lua
  rm /root/currentState/learningSpam
  touch /root/currentState/spamLearned
}

function findSpam {
  touch /root/currentState/searchingSpam
  /usr/bin/imapfilter -c /root/imapfilter/spamFilter.lua
  rm /root/currentState/searchingSpam
  touch /root/currentState/spamSearched
}

function main {
  echo "starting Main Loop"
  scheduledTime=$(printf "%02d:%02d" "$CRON_HOUR" "$CRON_MINUTE")
  while true; do
    now=$(date +%s)
    # Most recent scheduled occurrence: today's scheduled time if it has
    # passed, otherwise yesterday's.
    todaySched=$(date -d "$(date +%F) $scheduledTime" +%s)
    if (( now >= todaySched )); then occ=$todaySched; else occ=$(( todaySched - 86400 )); fi
    last=$(date -r /root/currentState/spamLearned +%s 2>/dev/null || echo 0)
    # Catch-up: learn only if we have not learned since that occurrence, so a
    # day is never skipped when the loop was busy at the exact minute (long
    # scans, coarse INTERVAL_MINUTES) or the schedule sits near midnight.
    if (( last < occ )); then
      learnSpam
    fi
    findSpam
    sleep $(( intervalSeconds - 10#$(date +%S) ))
  done
}

echo "delete isbg old lockfile if present"
rm -f /var/lib/spamassassin/.cache/isbg/lock

echo "running sa-learn"
# As the spamd user (helper-home DB, not root's); wrapped in "su -c" so
# sa-learn's --force-expire flag is not parsed as a su option.
su -c "sa-learn --force-expire" $USERNAME

echo "starting spamassassin"
service spamd start

learnSpam

main


