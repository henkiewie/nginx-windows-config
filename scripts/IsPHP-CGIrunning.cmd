@ECHO OFF
REM Start php-cgi
tasklist /FI "IMAGENAME eq php-cgi.exe" 2>NUL | find /I /N "php-cgi">NUL
IF NOT "%ERRORLEVEL%"=="0" (
   REM Nginx is NOT running, so start it
   c:
   cd \nginx
   call startFast-cgi.cmd
   ECHO php-cgi started.
) else (
   ECHO php-cgi is already running.
)
