#!/bin/bash
# sample.sh OUT.csv: SSD reads, page cache, 2 MB pages and CPU while the model server runs
read -r pk _ < /run/moe-disk
cg=/sys/fs/cgroup$(systemctl show moe-server.service -p ControlGroup --value)
echo "epoch,disk_read_mib,anon_shmem_mib,file_mib,refault_file,majfault,anon_thp_mib,shmem_thp_mib,cpu_busy,cpu_iowait,cpu_total" > "$1"
while systemctl is-active -q moe-server.service; do
    m=$(awk '{v[$1]=$2} END {printf "%d,%d,%d,%d,%d,%d", (v["anon"]+v["shmem"])/1048576, (v["file"]-v["shmem"])/1048576, v["workingset_refault_file"], v["pgmajfault"], v["anon_thp"]/1048576, v["shmem_thp"]/1048576}' "$cg/memory.stat") || break
    c=$(awk '/^cpu /{t=0; for(i=2;i<=9;i++) t+=$i; printf "%d,%d,%d", t-$5-$6, $6, t}' /proc/stat)
    echo "$(date +%s.%N | cut -c1-14),$(awk '{printf "%d", $3/2048}' "/sys/class/block/$pk/stat"),$m,$c" >> "$1"
    sleep 1
done
