//
//  LYRegionTweak.m —— 诊断版（最小 dylib）
//
//  这不是正式功能版，而是一次性诊断：
//  纯 C、零 Objective-C、零 Foundation，constructor 里只用底层 syscall 写标记文件。
//
//  目的：判定「触摸服务起不来」到底是 dylib 加载层面被系统拦截，
//  还是 tweak 的 Objective-C 代码导致。
//
//  判定方法：
//    - 若安装后触摸服务能启动 → 说明 dylib 加载层面没问题，
//      之前的失败是 Objective-C hook 代码导致，可继续在代码层修。
//    - 检查 /var/mobile/Library/Caches/ly_diag.txt 是否生成：
//      有内容 → constructor 执行了，ObjC runtime 也已就绪，可安全写 hook。
//      无文件 → constructor 没执行，dylib 在 dyld 加载阶段就被拦。
//
#include <unistd.h>
#include <fcntl.h>

__attribute__((constructor)) static void LYDiagEntry(void) {
    const char *path = "/var/mobile/Library/Caches/ly_diag.txt";
    int fd = open(path, O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd >= 0) {
        const char msg[] = "LY-DIAG: dylib loaded, constructor ran.\n";
        (void)write(fd, msg, sizeof(msg) - 1);
        (void)close(fd);
    }
}
