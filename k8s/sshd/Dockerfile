# Non-root sshd sidecar: passes Pod Security "restricted", only tunnels to epmd and distribution.
FROM debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends openssh-server \
  && rm -rf /var/lib/apt/lists/* /etc/ssh/ssh_host_* \
  && useradd --uid 1001 --create-home --shell /bin/bash voyager
COPY sshd_config /etc/ssh/sshd_config
USER 1001
EXPOSE 2222
CMD ["/usr/sbin/sshd", "-D", "-e"]
