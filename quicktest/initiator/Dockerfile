FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y strongswan-swanctl charon-systemd iputils-ping tcpdump && rm -rf /var/lib/apt/lists/*
CMD ["/usr/sbin/charon-systemd"]
