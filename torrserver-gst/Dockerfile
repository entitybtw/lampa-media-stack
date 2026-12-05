FROM debian:trixie-slim

ENV DEBIAN_FRONTEND=noninteractive
ENV TS_CONF_PATH=/opt/ts/config
ENV TS_LOG_PATH=/opt/ts/log
ENV TS_TORR_DIR=/opt/ts/torrents
ENV TS_PORT=8090

# ffmpeg and the GStreamer plugins are what make AC3/DTS -> AAC and
# AVI -> H.264/AAC fMP4 HLS transcoding work.  Without them TorrServer can
# still stream, but clients that cannot decode AC3/DTS will have no sound.
RUN apt-get update && apt-get install -y --no-install-recommends \
      ca-certificates \
      tzdata \
      ffmpeg \
      gstreamer1.0-tools \
      gstreamer1.0-plugins-base \
      gstreamer1.0-plugins-base-apps \
      gstreamer1.0-plugins-good \
      gstreamer1.0-plugins-bad \
      gstreamer1.0-plugins-ugly \
      gstreamer1.0-libav \
    && rm -rf /var/lib/apt/lists/*

COPY docker-entrypoint.sh /docker-entrypoint.sh
# Put a GStreamer-enabled TorrServer build here, named exactly like this.
# Download it from https://github.com/YouROK/TorrServer/releases
COPY TorrServer-gst-linux-amd64 /usr/bin/torrserver
RUN chmod +x /usr/bin/torrserver /docker-entrypoint.sh

CMD ["/bin/sh", "-c", "/docker-entrypoint.sh"]
