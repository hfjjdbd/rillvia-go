package cachefile

import (
	"crypto/sha256"
	"encoding/hex"
	"net/url"
	"strings"

	"github.com/metacubex/mihomo/log"

	"github.com/metacubex/bbolt"
)

// 独立桶，不回读历史裸名称键。
var scopedHeaders = []byte("subscriptioninfo-http-v2")

// 仅规范化不改变 HTTP 请求语义的部分，保留路径、查询顺序和认证差异。
func SubscriptionKey(source, raw string) string {
	u, err := url.Parse(strings.TrimSpace(raw))
	if err != nil || source == "" || u.Hostname() == "" || (u.Scheme != "http" && u.Scheme != "https") {
		return ""
	}
	u.Host = strings.ToLower(u.Host)
	if u.Scheme == "https" && u.Port() == "443" || u.Scheme == "http" && u.Port() == "80" {
		u.Host = strings.TrimSuffix(u.Host, ":"+u.Port())
	}
	u.Fragment = ""
	if u.Path == "" {
		u.Path = "/"
	}
	sum := sha256.Sum256([]byte("http\x00" + source + "\x00" + u.String()))
	return hex.EncodeToString(sum[:])
}

func (c *CacheFile) SetSubscriptionInfo(name string, userInfo string) {
	if name == "" {
		return
	}
	if c.DB == nil {
		return
	}

	err := c.DB.Batch(func(t *bbolt.Tx) error {
		bucket, err := t.CreateBucketIfNotExists(scopedHeaders)
		if err != nil {
			return err
		}

		if userInfo == "" {
			return bucket.Delete([]byte(name))
		}
		return bucket.Put([]byte(name), []byte(userInfo))
	})
	if err != nil {
		log.Warnln("[CacheFile] write cache to %s failed: %s", c.DB.Path(), err.Error())
		return
	}
}
func (c *CacheFile) GetSubscriptionInfo(name string) (userInfo string) {
	if name == "" {
		return
	}
	if c.DB == nil {
		return
	}
	c.DB.View(func(t *bbolt.Tx) error {
		if bucket := t.Bucket(scopedHeaders); bucket != nil {
			if v := bucket.Get([]byte(name)); v != nil {
				userInfo = string(v)
			}
		}
		return nil
	})

	return
}
