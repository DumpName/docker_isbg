ARG ARCH=
FROM ${ARCH}debian:trixie-20261020-slim
ARG BUILD_DATE
ARG VCS_REF
LABEL org.label-schema.build-date=$BUILD_DATE \
    org.label-schema.license="GNU GPL-3.0" \
    org.label-schema.name=spamassassin \
    org.label-schema.vcs-ref=$VCS_REF
SHELL ["/bin/bash", "-c"]

#Set Environment Variables
ENV DEBIAN_FRONTEND=noninteractive \
    TZ=UTC \
    CRON_HOUR=1 CRON_MINUTE=30 \
    HAM_BATCH_SIZE=50 SPAM_BATCH_SIZE=50 FILTER_BATCH_SIZE=50 \
    MAX_MAIL_SIZE=120000 \
    USERNAME=debian-spamd \
    EXTRA_OPTIONS= \
    PYZOR_SITE=public.pyzor.org:24441 \
    DETAILED_LOGGING="false" \
    LIST_FOLDERS="false" \
    INTERVAL_MINUTES=1

#Set Versions of used Software
ARG SPAMC_VERSION=4.0.1-5
ARG SPAMD_VERSION=4.0.1-5
ARG PYZOR_VERSION=1:1.1.2-1
ARG RAZOR_VERSION=1:2.85-11
ARG IMAPFILTER_VERSION=1:2.8.2+1-0.2+b1
ARG ISBG_VERSION=2.3.1
ARG SPAMD_UID=783
ARG PYTHON_VERSION=3.13.5-1

# Install dependencies, configure the SpamAssassin user/daemon and set up the
# isbg venv - then purge the build-time-only packages and clean the apt caches.
# Everything happens in ONE layer on purpose: purging in a later layer would
# keep the deleted files in the image forever (dead data).
RUN apt-get update && \
    apt-get -y --no-install-recommends install \
        ca-certificates curl \
        libmail-dkim-perl libnet-ident-perl gpg gpg-agent \
        python3=$PYTHON_VERSION \
        python3-pip python3-venv \
        pyzor=$PYZOR_VERSION \
        razor=$RAZOR_VERSION \
        imapfilter=$IMAPFILTER_VERSION \
        spamd=$SPAMD_VERSION \
        spamc=$SPAMC_VERSION && \
# SpamAssassin daemon user + config
    usermod --uid $SPAMD_UID $USERNAME && \
    usermod --shell /bin/bash $USERNAME && \
    usermod --home /var/lib/spamassassin $USERNAME && \
    rm /etc/mail/spamassassin/local.cf && \
    rm -f /etc/default/spamd && echo "ENABLED=1" >> /etc/default/spamd && \
    sed -i 's/^logfile = .*$/logfile = \/dev\/stderr/g' /etc/razor/razor-agent.conf && \
# isbg venv (--no-cache-dir: no pip cache is written, nothing to purge later)
    mkdir /usr/local/pythonVenv && \
    python3 -m venv /usr/local/pythonVenv && \
    /usr/local/pythonVenv/bin/pip install --no-cache-dir isbg==$ISBG_VERSION && \
    rm /usr/local/pythonVenv/lib/python3.13/site-packages/isbg/imaputils.py && \
# pip is only needed at build time; drop it from the venv (not used at runtime)
    rm -rf /usr/local/pythonVenv/lib/python3.13/site-packages/pip* \
           /usr/local/pythonVenv/bin/pip* && \
# build-time-only packages (system pip/venv) + apt caches - gone in this same layer
    apt-get purge -y python3-pip python3-venv \
        python-pip-whl python3-setuptools python3-pkg-resources python3-wheel && \
    apt-get autoremove -y && \
    apt-get clean && \
    rm -rf /var/lib/apt/lists/* /tmp/* /var/log/* /root/.cache/* && \
# runtime-irrelevant files: perl dev headers/pod docs, package docs
# (copyright/license files kept), man pages
    find /usr/lib -path '*/perl/*' \( -name '*.h' -o -name '*.pod' \) -delete && \
    find /usr/share/doc -type f ! -name copyright -delete && \
    find /usr/share/doc -depth -type d -empty -delete && \
    rm -rf /usr/share/man

# add imapfilter files (COPY creates /root/imapfilter/)
COPY imapfilterExec/* /root/imapfilter/
COPY spamassassinConf/* /etc/mail/spamassassin/
COPY scripts/* /root/
RUN chmod +x /root/*.sh
# patched isbg module (replaces the pip-installed imaputils.py)
COPY isbg/* /usr/local/pythonVenv/lib/python3.13/site-packages/isbg/

VOLUME ["/var/lib/spamassassin"]
VOLUME ["/var/lib/mailaccounts"]
ENTRYPOINT ["/root/startup.sh"]
HEALTHCHECK --interval=1m --timeout=10s --start-period=5m \
    CMD /root/status.sh