# AlmaLinux 8 (EPEL enabled, like the server) with systemd + Apache (mpm_event, mod_cgid) and a thin fake cPanel
# layer, to test harden-06-memory-guard.sh. NOT a cPanel server: see README.
FROM almalinux:8
RUN dnf -y -q install epel-release && dnf -y -q install systemd httpd perl-interpreter perl-JSON-PP procps-ng util-linux \
        diffutils curl findutils cronie && dnf clean all && \
    systemctl mask systemd-logind.service getty.target console-getty.service
# fake cPanel layer
RUN mkdir -p /usr/local/cpanel/3rdparty/bin /scripts /etc/cpanel/ea4 \
        /etc/apache2/conf /etc/apache2/conf.d/includes /run/apache2 && \
    ln -s /usr/bin/perl /usr/local/cpanel/3rdparty/bin/perl && \
    touch /usr/local/cpanel/version
COPY fake-cpanel/Cpanel /usr/local/cpanel/Cpanel
COPY fake-cpanel/rebuildhttpdconf /scripts/rebuildhttpdconf
COPY fake-cpanel/ea4.conf /etc/cpanel/ea4/ea4.conf
COPY fake-cpanel/pre_virtualhost_global.conf fake-cpanel/pre_main_global.conf /etc/apache2/conf.d/includes/
COPY fake-cpanel/httpd.service /etc/systemd/system/httpd.service
# Apache: stock EL8 config as base, PID where cPanel keeps it, CGI enabled
RUN cp /etc/httpd/conf/httpd.conf /etc/httpd/conf/httpd.conf.dist && \
    sed -i 's|^Include conf.modules.d/\*.conf|Include /etc/httpd/conf.modules.d/*.conf|; s|^IncludeOptional conf.d/\*.conf|IncludeOptional /etc/httpd/conf.d/*.conf|' /etc/httpd/conf/httpd.conf.dist && \
    echo 'PidFile /run/apache2/httpd.pid' >> /etc/httpd/conf/httpd.conf.dist && \
    ln -sf /etc/apache2/conf/httpd.conf /etc/httpd/conf/httpd.conf && \
    echo 'd /run/apache2 0755 root root -' > /etc/tmpfiles.d/apache2.conf && \
    rm -f /etc/httpd/conf.d/welcome.conf && \
    chmod +x /scripts/rebuildhttpdconf && /scripts/rebuildhttpdconf && \
    systemctl enable httpd crond
COPY php-cgi.py /var/www/cgi-bin/php-cgi
COPY hog.py /usr/local/bin/hog
RUN chmod +x /var/www/cgi-bin/php-cgi /usr/local/bin/hog && \
    cp /usr/libexec/platform-python3.6 /usr/local/bin/php-cgi && \
    cp /usr/libexec/platform-python3.6 /usr/local/bin/mariadbd
STOPSIGNAL SIGRTMIN+3
CMD ["/usr/sbin/init"]
