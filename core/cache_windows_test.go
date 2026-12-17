package core

import (
	"fmt"
	"os"
	"testing"

	"github.com/metacubex/mihomo/component/profile/cachefile"
	C "github.com/metacubex/mihomo/constant"
)

// cachefile.Cache 用 sync.Once 初始化。先在进程独立目录打开它，避免占用
// 任一测试的 t.TempDir，所有配置测试结束后先关 Bolt 再删除缓存目录。
func TestMain(m *testing.M) {
	dir, err := os.MkdirTemp("", "flclash-core-test-")
	if err != nil {
		panic(err)
	}
	C.SetHomeDir(dir)
	db := cachefile.Cache()
	code := 1
	if db.DB == nil {
		fmt.Fprintln(os.Stderr, "无法打开测试缓存")
	} else {
		code = m.Run()
	}
	check := func(err error) {
		if err != nil {
			fmt.Fprintln(os.Stderr, err)
			if code == 0 {
				code = 1
			}
		}
	}
	if db.DB != nil {
		check(db.Close())
	}
	check(os.RemoveAll(dir))
	os.Exit(code)
}
