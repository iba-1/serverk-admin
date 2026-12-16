#!/usr/libexec/platform-python
# CGI stand-in for an ea-php53 request: ~50 MB resident for HOLD seconds.
# Installed as /var/www/cgi-bin/php-cgi so the kernel/earlyoom see "php-cgi".
import os, sys, time
qs = dict(kv.split("=", 1) for kv in os.environ.get("QUERY_STRING", "").split("&") if "=" in kv)
mb = int(qs.get("mb", 50))
hold = int(qs.get("hold", 20))
blob = bytearray(mb * 1024 * 1024)
for i in range(0, len(blob), 4096):
    blob[i] = 1
time.sleep(hold)
sys.stdout.write("Content-Type: text/plain\r\n\r\nok %d\n" % mb)
