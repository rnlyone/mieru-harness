# Mieru reports site

`public_html/` is uploaded to mh-reports.ruzman.my.id. `api/config.php` is not kept here: it holds
the SHA-256 of the reading token, and the token itself is in `~/.config/mieru-reports/token`
on the developer's Mac. Reports are stored as JSON in `domains/mh-reports.ruzman.my.id/reports-data/`.
Read them with `tools/reports.sh`.
