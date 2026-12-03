package main

import (
	"context"
	"flag"
	"log"
	"net/http"
	"os"
	"os/signal"
	"syscall"
	"time"

	"dev.jync/server/internal/hub"
)

func main() {
	httpAddr := flag.String("http", "0.0.0.0:27186", "HTTP & WebSocket listen address")
	udpAddr := flag.String("udp", "0.0.0.0:27185", "Direct LAN UDP fast-path listen address")
	adbPort := flag.Int("adb-port", 27183, "Local ADB forward TCP port")
	adbPath := flag.String("adb-path", "", "Optional explicit path to adb binary")
	flag.Parse()

	ctx, stop := signal.NotifyContext(context.Background(), os.Interrupt, syscall.SIGTERM)
	defer stop()

	h := hub.New(hub.Config{
		HTTPAddr: *httpAddr,
		UDPAddr:  *udpAddr,
		ADBPort:  *adbPort,
		ADBPath:  *adbPath,
	})

	if err := h.Start(ctx); err != nil {
		log.Fatalf("[jyncd] startup failed: %v", err)
	}

	srv := &http.Server{
		Addr:              *httpAddr,
		Handler:           h.Handler(),
		ReadHeaderTimeout: 10 * time.Second,
	}

	go func() {
		log.Printf("[jyncd] HTTP & WebSocket server listening on %s", *httpAddr)
		if err := srv.ListenAndServe(); err != nil && err != http.ErrServerClosed {
			log.Fatalf("[jyncd] http server error: %v", err)
		}
	}()

	<-ctx.Done()
	log.Printf("[jyncd] shutting down…")

	shutCtx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	_ = srv.Shutdown(shutCtx)
	h.Stop()
}
