package listener

import "errors"

func StopListener() { _ = stopListeners() }

// TunnelAddresses 返回实际绑定的地址，包括系统分配的端口。
func TunnelAddresses() (tcp, udp []string) {
	tunnelMux.Lock()
	defer tunnelMux.Unlock()
	for _, l := range tunnelTCPListeners {
		tcp = append(tcp, l.Address())
	}
	for _, l := range tunnelUDPListeners {
		udp = append(udp, l.Address())
	}
	return
}

// 停机还需要停止由配置创建的具名接入点，并报告任何关闭失败。
func StopForShutdown() error {
	err := stopListeners()
	Cleanup()
	tunnelMux.Lock()
	for key, l := range tunnelTCPListeners {
		err = errors.Join(err, l.Close())
		delete(tunnelTCPListeners, key)
	}
	for key, l := range tunnelUDPListeners {
		err = errors.Join(err, l.Close())
		delete(tunnelUDPListeners, key)
	}
	tunnelMux.Unlock()
	inboundMux.Lock()
	defer inboundMux.Unlock()
	for name, in := range inboundListeners {
		err = errors.Join(err, in.Close())
		delete(inboundListeners, name)
	}
	return err
}

func stopListeners() (err error) {

	if socksListener != nil {
		err = errors.Join(err, socksListener.Close())
		socksListener = nil
	}

	if socksUDPListener != nil {
		err = errors.Join(err, socksUDPListener.Close())
		socksUDPListener = nil
	}

	if httpListener != nil {
		err = errors.Join(err, httpListener.Close())
		httpListener = nil
	}

	if redirListener != nil {
		err = errors.Join(err, redirListener.Close())
		redirListener = nil
	}

	if redirUDPListener != nil {
		err = errors.Join(err, redirUDPListener.Close())
		redirUDPListener = nil
	}

	if tproxyListener != nil {
		err = errors.Join(err, tproxyListener.Close())
		tproxyListener = nil
	}

	if tproxyUDPListener != nil {
		err = errors.Join(err, tproxyUDPListener.Close())
		tproxyUDPListener = nil
	}

	if mixedListener != nil {
		err = errors.Join(err, mixedListener.Close())
		mixedListener = nil
	}

	if mixedUDPLister != nil {
		err = errors.Join(err, mixedUDPLister.Close())
		mixedUDPLister = nil
	}

	if tunLister != nil {
		err = errors.Join(err, tunLister.Close())
		tunLister = nil
	}

	if shadowSocksListener != nil {
		err = errors.Join(err, shadowSocksListener.Close())
		shadowSocksListener = nil
	}

	if vmessListener != nil {
		err = errors.Join(err, vmessListener.Close())
		vmessListener = nil
	}

	if tuicListener != nil {
		err = errors.Join(err, tuicListener.Close())
		tuicListener = nil
	}
	return err
}
