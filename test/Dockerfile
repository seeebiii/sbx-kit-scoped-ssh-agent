FROM debian:trixie-slim
RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends openssh-client openssh-server openssl socat \
    netcat-openbsd python3 procps >/dev/null \
 && rm -rf /var/lib/apt/lists/* && mkdir -p /run/sshd && useradd -m -u 1000 agent && install -d -o agent /env /env2
USER agent
WORKDIR /home/agent
