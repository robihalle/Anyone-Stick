
/^[ \t]*\[/ { section=$0; gsub(/[ \t\r]/,"",section) }
(section=="" || section=="[all]") && /^[ \t]*dtoverlay=dwc2([, \t#]|$)/ {next}
/^# Anyone Stick USB peripheral$/ {next}
{print}
END {
    if (section!="[all]") print "[all]"
    print "# Anyone Stick USB peripheral"
    print "dtoverlay=dwc2,dr_mode=peripheral"
}
