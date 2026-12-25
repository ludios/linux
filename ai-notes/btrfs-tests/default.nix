# What the scripts here need from nixpkgs: `kernel` (a shell that can build 6.18 and 7.3), and for the VM `qemu`, `busybox` and `tools`.
{ pkgs ? import <nixpkgs> { } }:
{
  kernel = pkgs.mkShell { inputsFrom = [ pkgs.linux_6_18 ]; packages = [ pkgs.pahole ]; hardeningDisable = [ "all" ]; };
  qemu = pkgs.qemu_kvm;
  busybox = pkgs.pkgsStatic.busybox;
  tools = pkgs.buildEnv {
    name = "btrfs-tests-tools";
    ignoreCollisions = true;
    paths = with pkgs; [ xfstests bash coreutils util-linux btrfs-progs xfsprogs e2fsprogs fio lvm2 kmod gawk gnused gnugrep findutils diffutils procps psmisc acl attr perl bc python3 duperemove trace-cmd fsverity-utils openssl keyutils libcap which gnutar gzip zstd iproute2 hostname killall quota time strace gcc unixtools.getconf ];
  };
}
