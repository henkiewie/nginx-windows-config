@ECHO OFF
ECHO Starting PHP FastCGI...
set PATH=C:\php7;%PATH%
set PHP_FCGI_CHILDREN=15
set PHP_FCGI_MAX_REQUESTS=1000
c:\nginx\RunHiddenConsole.exe C:\php7\php-cgi.exe -b 127.0.0.1:9999