package main

import (
	"context"
	"flag"
	"fmt"
	"log"
	"net/http"
	"os"
	"os/signal"
	"runtime"
	"syscall"
	"time"

	"dev.jync/server/internal/hub"
	"dev.jync/server/internal/linuxhost"
)

// Version is stamped at build time via `-ldflags "-X main.Version=vX.Y.Z"`.
var Version = "dev"

func main() {
	httpAddr := flag.String("http", "0.0.0.0:27186", "HTTP & WebSocket listen address")
	udpAddr := flag.String("udp", "0.0.0.0:27185", "Direct LAN UDP fast-path listen address")
	adbPort := flag.Int("adb-port", 27183, "Local ADB forward TCP port")
	adbPath := flag.String("adb-path", "", "Optional explicit path to adb binary")
	enableLinuxHost := flag.Bool("linux-host", runtime.GOOS == "linux", "Run embedded Omarchy Linux host (Hyprland Deck, uinput Trackpad, Virtual Monitor, Notifications, Camera, Web Control Center)")
	showVersion := flag.Bool("version", false, "Print jyncd version and exit")
	flag.Parse()

	if *showVersion {
		fmt.Printf("jyncd %s (%s/%s)\n", Version, runtime.GOOS, runtime.GOARCH)
		return
	}

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	h := hub.New(hub.Config{
		HTTPAddr: *httpAddr,
		UDPAddr:  *udpAddr,
		ADBPort:  *adbPort,
		ADBPath:  *adbPath,
		Version:  Version,
	})

	var lxHost *linuxhost.Host
	if *enableLinuxHost {
		lxHost = linuxhost.NewHost(h.SendToAndroid)
		h.AttachLocalHost(lxHost.HandleInboundFrame, lxHost.OnAndroidConnected)
		h.RegisterExtraRoutes(lxHost.RegisterRoutes)
		lxHost.Start(ctx)
	}

	if err := h.Start(ctx); err != nil {
		log.Fatalf("[jyncd] startup failed: %v", err)
	}

	srv := &http.Server{
		Addr:              *httpAddr,
		Handler:           h.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	go func() {
		log.Printf("[jyncd %s] HTTP & WebSocket server listening on %s", Version, *httpAddr)
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("[jyncd] http server error: %v", err)
		}
	}()

	<-ctx.Done()
	log.Printf("[jyncd] shutting down…")

	if lxHost != nil {
		lxHost.Stop()
	}
	shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = srv.Shutdown(shutCtx)
	h.Stop()
}
