#!/bin/sh
# HTTP->HTTPS redirect is on by default. FORCE_HTTPS=false removes it, for installs
# that terminate TLS in front of Traefik (it would otherwise redirect forever).
case "${FORCE_HTTPS:-true}" in
    false|False|FALSE|0|no|off)
        sed -i '/# BEGIN force-https/,/# END force-https/d' /etc/nginx/conf.d/default.conf
        echo "force-https: redirect disabled (FORCE_HTTPS=${FORCE_HTTPS})"
        ;;
esac
