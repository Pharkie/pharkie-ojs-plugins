# Build stage: install Stripe PHP SDK
FROM composer:2 AS stripe-deps
COPY plugins/stripe-payment/composer.json plugins/stripe-payment/composer.lock /app/
WORKDIR /app
RUN composer install --no-dev --no-interaction --optimize-autoloader

# OJS 3.5.0-7 (LTS), pinned by digest so a rebuild of the tag upstream cannot
# change what was tested. It ships PHP 8.3.37, past the PHP2Shell fix in
# 8.3.36, so the patched-PHP stage the 3_5_0-3 image needed is gone.
#
# Upgrading OJS: change this line, rebuild, recreate, then run tools/upgrade.php
# (docs/ojs-upgrade.md). The new code reaches the ojs_data volume by itself
# (entrypoint.sh, "Sync the OJS code").
FROM pkpofficial/ojs:3_5_0-7@sha256:c8fd14f36c2e7d2874c8e29abff51f1a73804b8be1d89099b32d7b7197f3a9c4

USER root

# PHP2Shell (CVE-2026-109618, CVE-2026-109619) is fixed in 8.3.36: refuse a
# base image older than that.
RUN php -r 'exit(version_compare(PHP_VERSION, "8.3.36", ">=") ? 0 : 1);'

# envsubst for config templating, the mariadb client for the entrypoint's
# database checks, rsync for the code sync
RUN mkdir -p /var/lib/apt/lists/partial && apt-get update \
    && apt-get install -y --no-install-recommends gettext-base default-mysql-client jq rsync \
    && rm -rf /var/lib/apt/lists/* \
    && mkdir -p /var/www/files/temp && chown www-data:www-data /var/www/files/temp

# Stripe plugin vendor deps (from build stage)
COPY --from=stripe-deps /app/vendor/ /opt/stripe-vendor/

# Core patches (OJS bugs that can't wait for upstream fixes). Each exits
# non-zero when its target has changed, so an OJS release that moved a
# patch's code fails here, at build, and never reaches the box.
COPY docker/ojs/patches/ /opt/ojs-patches/
RUN php /opt/ojs-patches/crossref-error-details.php \
    && php /opt/ojs-patches/skip-remote-schema-validation.php \
    && php /opt/ojs-patches/recommend-by-similarity.php \
    && php /opt/ojs-patches/citation-style-dropdown.php \
    && php /opt/ojs-patches/recommend-by-author.php \
    && php /opt/ojs-patches/editorial-history-locale.php \
    && php /opt/ojs-patches/subscription-reminder-from-cron.php

# The patched code, kept where the ojs_data volume cannot hide it. Docker fills
# a named volume from the image only when the volume is created, so a new image
# alone would leave the old OJS running. The entrypoint copies this into the
# volume whenever ojs-code.id differs from the one the volume last received.
RUN cp -a /var/www/html /opt/ojs-code \
    && rm -f /opt/ojs-code/config.inc.php \
    && (cd /opt/ojs-code && find . -type f ! -path './cache/*' -print0 | LC_ALL=C sort -z | xargs -0 sha256sum) \
       | sha256sum | cut -c1-16 > /opt/ojs-code.id

# Branding assets (logo, favicon, homepage image, sidebar banners) — applied by setup-ojs.sh
COPY docker/ojs/branding/ /opt/ojs-branding/
