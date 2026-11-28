case ":$PATH:" in
    *:/snap/bin:*) ;;
    *) export PATH="$PATH:/snap/bin:/var/lib/snapd/snap/bin" ;;
esac
