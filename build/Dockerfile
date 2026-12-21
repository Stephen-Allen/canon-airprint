# Print server for a Canon UFRII LT printer (built for the MF4370dn): CUPS + AirPrint (avahi)
# + Canon's UFRII LT 5.70 driver. Nothing network-specific is baked in: the printer URI, extra
# server names and admin hosts come from environment variables at run time (see ../build.sh).

# Canon's .deb depends on GTK (only for its settings GUI, cngplp2) and its postinst runs
# GUI/desktop setup that cannot work in a container. Repack it without both.
FROM debian:trixie-slim AS repack
COPY linux-UFRII-drv-v570-us-18.tar.gz /tmp/
RUN set -eux; cd /tmp; \
    deb=linux-UFRII-drv-v570-us/x64/Debian/cnrdrvcups-ufr2-us_5.70-1.18_amd64.deb; \
    tar xzf linux-UFRII-drv-v570-us-18.tar.gz "$deb"; \
    dpkg-deb -R "$deb" pkg; \
    sed -i 's/, libgtk-3-0//' pkg/DEBIAN/control; \
    ! grep -q gtk pkg/DEBIAN/control; \
    printf '#!/bin/sh\nexit 0\n' > pkg/DEBIAN/postinst; \
    dpkg-deb -b pkg /cnrdrvcups-ufr2-us.deb

FROM debian:trixie-slim
ENV DEBIAN_FRONTEND=noninteractive
RUN --mount=type=bind,from=repack,source=/cnrdrvcups-ufr2-us.deb,target=/tmp/cnrdrvcups-ufr2-us.deb \
    set -eux; apt-get update; \
    apt-get install -y --no-install-recommends \
        cups cups-bsd cups-client cups-filters avahi-daemon avahi-utils dbus libxml2 \
        /tmp/cnrdrvcups-ufr2-us.deb; \
    rm -rf /var/lib/apt/lists/*; \
    # libxml2 is an undeclared driver dependency (normally pulled in through GTK): without it the
    # rastertoufr2 filter dies, the job still says "completed" and nothing prints. Fail the build if
    # any driver binary other than the two GUI tools (cngplp2, cnsetuputil2) is missing a library.
    for f in $(dpkg -L cnrdrvcups-ufr2-us); do \
        [ -f "$f" ] && [ "$(head -c4 "$f" | tail -c3)" = "ELF" ] || continue; \
        case "$f" in */cngplp2|*/cnsetuputil2) continue;; esac; \
        if ldd "$f" | grep -q 'not found'; then echo "missing libs: $f"; ldd "$f" | grep 'not found'; exit 1; fi; \
    done; \
    sed -i -E 's/^#?use-ipv6=.*/use-ipv6=no/' /etc/avahi/avahi-daemon.conf; \
    rm -f /etc/avahi/services/*.service; \
    # Debian's own cups-files.conf, logging errors to stderr (docker logs). Seeds an empty /etc/cups volume.
    sed -i -E '/^#?ErrorLog /d' /etc/cups/cups-files.conf; echo 'ErrorLog stderr' >> /etc/cups/cups-files.conf; \
    cp -a /etc/cups /usr/local/share/cups-seed

COPY templates/ /usr/local/share/printers/
COPY entrypoint.sh set-admin-password healthcheck /usr/local/bin/
RUN chmod 755 /usr/local/bin/entrypoint.sh /usr/local/bin/set-admin-password /usr/local/bin/healthcheck

ENV PRINTER_URI="" \
    PRINTER_QUEUE="Canon_MF4370dn" \
    PRINTER_INFO="Canon MF4370dn" \
    PRINTER_PPD="CNRCUPSMF4390ZS.ppd" \
    PRINTER_MAKE_MODEL="Canon MF4360-4390" \
    PRINTER_PRODUCT="(mf4390)" \
    CUPS_SERVER_ALIAS="" \
    CUPS_ADMIN_ALLOW="" \
    AIRPRINT_SERVICE="1"

# The template must render to a valid cupsd.conf, and the default PPD must exist.
RUN set -eux; CUPS_SERVER_ALIAS=print.example.com CUPS_ADMIN_ALLOW="192.168.1.10 [fd00::]/8" \
        /usr/local/bin/entrypoint.sh --check; \
    test -f "/usr/share/cups/model/$PRINTER_PPD"

EXPOSE 631
# Healthy = CUPS running and the printer published over mDNS (AirPrint); see healthcheck.
HEALTHCHECK --interval=60s --timeout=10s --start-period=60s --start-interval=5s CMD ["/usr/local/bin/healthcheck"]
ENTRYPOINT ["/usr/local/bin/entrypoint.sh"]
