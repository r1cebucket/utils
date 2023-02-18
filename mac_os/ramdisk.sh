# usage:  $ramdisk.sh [capacity=4] [label=RamDisk]

# default capacity=4(gb)
capacity=3
if [ "$1" != "" ]; then
	capacity=$1
fi

# default label="RamDisk"
label="RamDisk"
if [ "$2" != "" ]; then
	label="$2"
fi

# 1(capacity)=2097152(ram)
ram=$(($capacity*2097152))

if ! test -e "/Volumes/$label" ; then
    diskutil partitionDisk $(hdiutil attach -nomount ram://$ram) GPTFormat APFS "$label" 1
fi

cp -R /Users/ricebucket/Ramdisk /Volumes

# cd /Volumes/RamDisk
# mkdir .Containers
# mkdir .Cache
# mkdir .ApplicationSupport
# mkdir .SavedApplicationState
# mkdir .SavedApplicationState/'Saved Application State'
# # ln -s /Volumes/RamDisk/.SavedApplicationState/'Saved Application State' /Users/ricebucket/Library

###############
# Containers #####
# ln -s /Volumes/RamDisk/.Containers/com.netease.163music /Users/ricebucket/Library/Containers
# ln -s /Volumes/RamDisk/.Containers/com.readdle.PDFExpert-Mac /Users/ricebucket/Library/Containers
# ln -s /Volumes/RamDisk/.Containers/com.tencent.qq /Users/ricebucket/Library/Containers
# ln -s /Volumes/RamDisk/.Containers/com.tencent.xinWeChat /Users/ricebucket/Library/Containers

# Application Support #####
# ln -s /Volumes/RamDisk/.ApplicationSupport/Thunder /Users/ricebucket/Library/'Application Support'
# ln -s /Volumes/RamDisk/.ApplicationSupport/ExpanDrive /Users/ricebucket/Library/'Application Support'
# ln -s /Volumes/RamDisk/.ApplicationSupport/com.NeatDownloadManager /Users/ricebucket/Library/'Application Support'

# Cache #####
# ln -s /Volumes/RamDisk/.Cache/IdeaIC2019.3 /Users/ricebucket/Library/Caches
# ln -s /Volumes/RamDisk/.Cache/Google /Users/ricebucket/Library/Caches
# ln -s /Volumes/RamDisk/.Cache/Google/Cookies /Users/ricebucket/Library/'Application Support'/Google/Chrome/Default
# ln -s /Users/ricebucket/Cache/Google/Cookies-journal /Users/ricebucket/Library/'Application Support'/Google/Chrome/Default


# # var #####
# mkdir .var
# mkdir .var/db
# mkdir .var/db/CoreDuet
# mkdir .var/db/CoreDuet/People
# mkdir .var/db/CoreDuet/Knowledge
# # ln -s /Volumes/RamDisk/.var/db/CoreDuet /private/var/db

# # mkdir .var/folders
# # mkdir .var/folders/kc
# # mkdir .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn
# # mkdir .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn/0
# # mkdir .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn/C

# # ln -s .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn/0 ~
# # ln -s .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn/C ~

# # cp -R /Users/ricebucket/var/folders/kc/vly1cf715t5brns60nc36j8w0000gn /Volumes/RamDisk/.var/folders/kc
# # sudo ln -s /Volumes/RamDisk/.var/folders/kc/vly1cf715t5brns60nc36j8w0000gn /private/var/folders/kc

###############


chmod -R 777 /Volumes/RamDisk
rm -rf /Volumes/RamDisk/init

launchctl unload /System/Library/LaunchAgents/com.apple.cloudd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.homed.plist
launchctl unload /System/Library/LaunchAgents/com.apple.SafariBookmarksSyncAgent.plist
launchctl unload /System/Library/LaunchAgents/com.apple.cloudphotosd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.iCloudUserNotifications.plist
launchctl unload /System/Library/LaunchAgents/com.apple.familycircled.plist
launchctl unload /System/Library/LaunchAgents/com.apple.photoanalysisd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.icloud.fmfd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.knowledge-agent.plist
launchctl unload /System/Library/LaunchAgents/com.apple.corespotlightd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.Spotlight.plist

launchctl unload /System/Library/LaunchAgents/com.apple.appstoreagent.plist
launchctl unload /System/Library/LaunchAgents/com.apple.appstoreupdateagent.plist
launchctl unload /System/Library/LaunchAgents/com.apple.touristd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.macos.studentd.plist



do shell script "
if ! test -e \"/Volumes/RamDisk\" ; then
    diskutil partitionDisk $(hdiutil attach -nomount ram://8388608) GPTFormat APFS \"RamDisk\" 1
fi


cp -R /Users/ricebucket/Ramdisk /Volumes

# cd /Volumes/RamDisk
# mkdir .Containers
# mkdir .Cache
# mkdir .ApplicationSupport
# mkdir .SavedApplicationState
# mkdir .SavedApplicationState/'Saved Application State'
# # ln -s /Volumes/RamDisk/.SavedApplicationState/'Saved Application State' /Users/ricebucket/Library

###############
# Containers #####
# ln -s /Volumes/RamDisk/.Containers/com.netease.163music /Users/ricebucket/Library/Containers
# ln -s /Volumes/RamDisk/.Containers/com.readdle.PDFExpert-Mac /Users/ricebucket/Library/Containers
# ln -s /Volumes/RamDisk/.Containers/com.tencent.qq /Users/ricebucket/Library/Containers
# ln -s /Volumes/RamDisk/.Containers/com.tencent.xinWeChat /Users/ricebucket/Library/Containers

# Application Support #####
# ln -s /Volumes/RamDisk/.ApplicationSupport/Thunder /Users/ricebucket/Library/'Application Support'
# ln -s /Volumes/RamDisk/.ApplicationSupport/ExpanDrive /Users/ricebucket/Library/'Application Support'
# ln -s /Volumes/RamDisk/.ApplicationSupport/com.NeatDownloadManager /Users/ricebucket/Library/'Application Support'

# Cache #####
# ln -s /Volumes/RamDisk/.Cache/IdeaIC2019.3 /Users/ricebucket/Library/Caches
# ln -s /Volumes/RamDisk/.Cache/Google /Users/ricebucket/Library/Caches
# ln -s /Volumes/RamDisk/.Cache/Google/Cookies /Users/ricebucket/Library/'Application Support'/Google/Chrome/Default
# ln -s /Users/ricebucket/Cache/Google/Cookies-journal /Users/ricebucket/Library/'Application Support'/Google/Chrome/Default


# # var #####
# mkdir .var
# mkdir .var/db
# mkdir .var/db/CoreDuet
# mkdir .var/db/CoreDuet/People
# mkdir .var/db/CoreDuet/Knowledge
# # ln -s /Volumes/RamDisk/.var/db/CoreDuet /private/var/db

# # mkdir .var/folders
# # mkdir .var/folders/kc
# # mkdir .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn
# # mkdir .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn/0
# # mkdir .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn/C

# # ln -s .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn/0 ~
# # ln -s .var/folders/kc/vly1cf715t5brns60nc36j8w0000gn/C ~

# # cp -R /Users/ricebucket/var/folders/kc/vly1cf715t5brns60nc36j8w0000gn /Volumes/RamDisk/.var/folders/kc
# # sudo ln -s /Volumes/RamDisk/.var/folders/kc/vly1cf715t5brns60nc36j8w0000gn /private/var/folders/kc

###############


chmod -R 777 /Volumes/RamDisk
rm -rf /Volumes/RamDisk/init

launchctl unload /System/Library/LaunchAgents/com.apple.cloudd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.homed.plist
launchctl unload /System/Library/LaunchAgents/com.apple.SafariBookmarksSyncAgent.plist
launchctl unload /System/Library/LaunchAgents/com.apple.cloudphotosd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.iCloudUserNotifications.plist
launchctl unload /System/Library/LaunchAgents/com.apple.familycircled.plist
launchctl unload /System/Library/LaunchAgents/com.apple.photoanalysisd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.icloud.fmfd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.knowledge-agent.plist
launchctl unload /System/Library/LaunchAgents/com.apple.corespotlightd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.Spotlight.plist

launchctl unload /System/Library/LaunchAgents/com.apple.appstoreagent.plist
launchctl unload /System/Library/LaunchAgents/com.apple.appstoreupdateagent.plist
launchctl unload /System/Library/LaunchAgents/com.apple.touristd.plist
launchctl unload /System/Library/LaunchAgents/com.apple.macos.studentd.plist
"
