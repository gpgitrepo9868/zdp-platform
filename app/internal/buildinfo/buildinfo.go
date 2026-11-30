// Package buildinfo carries values injected at build time with -ldflags.
package buildinfo

// Version is set by the Dockerfile: -X zdp/internal/buildinfo.Version=<git sha>.
var Version = "dev"
