# A minimal Linux to try UVBox in: BusyBox for the shell and the commands
# UVBox does not have, and UVBox's applets first on PATH.
#
#   node examples/uvbox/build.mjs --runtime dist/runtimes/uvstack-vm-x86_64-linux-musl -o examples/uvbox/sandbox/uvbox
#   docker build -t uvbox-sandbox examples/uvbox/sandbox
#   docker run --rm -it uvbox-sandbox
FROM busybox:musl
COPY uvbox /opt/uvbox/uvbox
# The links are made by the toolbox itself, which checks it runs here.
RUN cd /opt/uvbox && for a in $(./uvbox --list); do ln -s uvbox "$a"; done
COPY motd /etc/motd
COPY profile /etc/profile
ENV PATH=/opt/uvbox:/bin:/sbin:/usr/bin:/usr/sbin
WORKDIR /root
CMD ["sh", "-l"]
