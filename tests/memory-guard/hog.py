#!/usr/libexec/platform-python
# Holds MB megabytes resident for SECONDS seconds. Copied under different names
# (php-cgi, mariadbd) so earlyoom's --prefer/--avoid regexes see real names.
import sys, time
mb, seconds = int(sys.argv[1]), int(sys.argv[2])
blob = bytearray(mb * 1024 * 1024)
for i in range(0, len(blob), 4096):
    blob[i] = 1
time.sleep(seconds)
