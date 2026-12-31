package main

import (
	"archive/tar"
	"archive/zip"
	"compress/gzip"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"time"

	"gopkg.in/yaml.v3"
)

// maxFileSize caps a downloaded archive and a binary extracted from one.
const maxFileSize = 256 << 20

type PlatformString struct {
	Default string
	Values  map[string]string
}

func (ps *PlatformString) UnmarshalYAML(value *yaml.Node) error {
	switch value.Kind {
	case yaml.ScalarNode:
		ps.Default = value.Value
		return nil
	case yaml.MappingNode:
		values := make(map[string]string)
		if err := value.Decode(&values); err != nil {
			return err
		}
		ps.Values = values
		return nil
	default:
		return fmt.Errorf("expected string or platform map, got YAML kind %d", value.Kind)
	}
}

func (ps PlatformString) ForPlatform(platform string) string {
	if ps.Values != nil {
		if value, ok := ps.Values[platform]; ok {
			return value
		}
	}
	return ps.Default
}

// ToolConfig represents a single tool configuration
type ToolConfig struct {
	Version       string            `yaml:"version"`
	Required      bool              `yaml:"required"`
	Description   string            `yaml:"description"`
	URLs          map[string]string `yaml:"urls"`
	SHA256        map[string]string `yaml:"sha256"` // Digest of the archive, by platform.
	Binary        string            `yaml:"binary"`
	ArchiveBinary PlatformString    `yaml:"archive_binary"` // Name inside archive, optionally platform-specific.
	Extract       string            `yaml:"extract"`
}

// ToolsConfig represents the full tools.yaml configuration
type ToolsConfig struct {
	Settings struct {
		VerifyChecksum bool `yaml:"verify_checksum"`
		RetryCount     int  `yaml:"retry_count"` // Attempts per download.
		Timeout        int  `yaml:"timeout"`     // Seconds per attempt.
	} `yaml:"settings"`
	Tools map[string]ToolConfig `yaml:"tools"`
}

// loadToolsConfig reads and parses etc/tools.yaml
func loadToolsConfig() (*ToolsConfig, error) {
	configPath := filepath.Join(getEtcDir(), "tools.yaml")

	data, err := os.ReadFile(configPath)
	if err != nil {
		return nil, fmt.Errorf("failed to read tools.yaml: %w", err)
	}

	var config ToolsConfig
	if err := yaml.Unmarshal(data, &config); err != nil {
		return nil, fmt.Errorf("failed to parse tools.yaml: %w", err)
	}

	return &config, nil
}

// handleTools handles the "dcx tools" subcommand
func handleTools(args []string) {
	if len(args) == 0 {
		toolsList("table")
		return
	}

	switch args[0] {
	case "list", "ls":
		format := "table"
		if len(args) > 1 {
			format = args[1]
		}
		toolsList(format)

	case "install", "add":
		if len(args) < 2 {
			fmt.Fprintln(os.Stderr, "Usage: dcx tools install <tool-name>")
			fmt.Fprintln(os.Stderr, "       dcx tools install --all")
			os.Exit(1)
		}
		force := len(args) > 2 && (args[2] == "--force" || args[2] == "-f")
		if args[1] == "--all" || args[1] == "all" {
			toolsInstallAll(force)
		} else {
			if err := toolsInstall(args[1], force); err != nil {
				fmt.Fprintf(os.Stderr, "Error: %v\n", err)
				os.Exit(1)
			}
		}

	case "fetch":
		if len(args) < 3 {
			fmt.Fprintln(os.Stderr, "Usage: dcx tools fetch <platform> <dir> [tool...]")
			os.Exit(1)
		}
		if err := toolsFetch(args[1], args[2], args[3:]); err != nil {
			fmt.Fprintf(os.Stderr, "Error: %v\n", err)
			os.Exit(1)
		}

	case "check":
		autoInstall := len(args) > 1 && args[1] == "--auto"
		if err := toolsCheck(autoInstall); err != nil {
			os.Exit(1)
		}

	case "help", "-h", "--help":
		printToolsHelp()

	default:
		fmt.Fprintf(os.Stderr, "Unknown tools command: %s\n", args[0])
		printToolsHelp()
		os.Exit(1)
	}
}

func toolsList(format string) {
	config, err := loadToolsConfig()
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}

	binDir := getBinDir()

	switch format {
	case "json":
		fmt.Println("[")
		first := true
		for name, tool := range config.Tools {
			if !first {
				fmt.Println(",")
			}
			first = false

			status := "missing"
			if _, err := findBinary(name); err == nil {
				status = "installed"
			}

			fmt.Printf(`  {"name": "%s", "version": "%s", "required": %t, "status": "%s"}`,
				name, tool.Version, tool.Required, status)
		}
		fmt.Println()
		fmt.Println("]")

	case "simple":
		for name := range config.Tools {
			status := "[ ]"
			if _, err := findBinary(name); err == nil {
				status = "[x]"
			}
			fmt.Printf("%s %s\n", status, name)
		}

	case "table":
		fallthrough
	default:
		fmt.Printf("%-12s %-10s %-10s %-10s %s\n", "Tool", "Version", "Required", "Status", "Path")
		fmt.Printf("%-12s %-10s %-10s %-10s %s\n", "----", "-------", "--------", "------", "----")

		for name, tool := range config.Tools {
			required := "no"
			if tool.Required {
				required = "yes"
			}

			status := "Missing"
			path := "-"

			foundPath, err := findBinary(name)
			if err == nil {
				path = foundPath
				if filepath.HasPrefix(foundPath, binDir) {
					status = "OK"
				} else {
					status = "System"
				}
			}

			fmt.Printf("%-12s %-10s %-10s %-10s %s\n", name, tool.Version, required, status, path)
		}
	}
}

func toolsInstall(name string, force bool) error {
	config, err := loadToolsConfig()
	if err != nil {
		return err
	}

	if _, ok := config.Tools[name]; !ok {
		return fmt.Errorf("unknown tool: %s", name)
	}

	destPath := filepath.Join(getBinDir(), name)

	// Check if already installed
	if !force && isExecutable(destPath) {
		fmt.Printf("%s is already installed at %s\n", name, destPath)
		return nil
	}

	return fetchTool(config, name, detectPlatform(), destPath)
}

// toolsFetch downloads the named tools, or all of them, for platform into dir.
// Without names, it leaves out the tools that have no release for platform.
func toolsFetch(platform, dir string, names []string) error {
	config, err := loadToolsConfig()
	if err != nil {
		return err
	}

	if len(names) == 0 {
		for name, tool := range config.Tools {
			if tool.URLs[platform] == "" {
				fmt.Printf("%s has no release for %s\n", name, platform)
				continue
			}
			names = append(names, name)
		}
		if len(names) == 0 {
			return fmt.Errorf("no tools for platform %s", platform)
		}
	}

	for _, name := range names {
		dest := filepath.Join(dir, name)
		if strings.HasPrefix(platform, "windows-") {
			dest += ".exe"
		}
		if err := fetchTool(config, name, platform, dest); err != nil {
			return fmt.Errorf("%s: %w", name, err)
		}
	}
	return nil
}

// fetchTool downloads, verifies and extracts a tool's binary to destPath.
func fetchTool(config *ToolsConfig, name, platform, destPath string) error {
	tool, ok := config.Tools[name]
	if !ok {
		return fmt.Errorf("unknown tool: %s", name)
	}
	url, ok := tool.URLs[platform]
	if !ok {
		return fmt.Errorf("no download URL for %s on platform %s", name, platform)
	}
	url = strings.ReplaceAll(url, "{version}", tool.Version)

	fmt.Printf("Installing %s v%s...\n", name, tool.Version)
	fmt.Printf("  URL: %s\n", url)

	if err := os.MkdirAll(filepath.Dir(destPath), 0755); err != nil {
		return err
	}
	archivePath := destPath + ".download"
	defer os.Remove(archivePath)

	fmt.Println("  Downloading...")
	timeout := time.Duration(config.Settings.Timeout) * time.Second
	if err := downloadFile(url, archivePath, timeout, config.Settings.RetryCount); err != nil {
		return fmt.Errorf("download failed: %w", err)
	}

	if config.Settings.VerifyChecksum {
		expected := tool.SHA256[platform]
		if expected == "" {
			return fmt.Errorf("no sha256 for %s on platform %s", name, platform)
		}
		if err := verifyChecksum(archivePath, expected); err != nil {
			return err
		}
	}

	// Extract - use ArchiveBinary if defined (for tools with different names in archive)
	fmt.Println("  Extracting...")
	binaryToFind := name
	if archiveBinary := tool.ArchiveBinary.ForPlatform(platform); archiveBinary != "" {
		binaryToFind = archiveBinary
	}
	extract := extractFromTarGz
	if tool.Extract == "zip" || strings.HasSuffix(url, ".zip") {
		extract = extractFromZip
	}
	if err := extract(archivePath, binaryToFind, destPath); err != nil {
		return fmt.Errorf("extraction failed: %w", err)
	}

	fmt.Printf("  Installed: %s\n", destPath)
	return nil
}

func toolsInstallAll(force bool) {
	config, err := loadToolsConfig()
	if err != nil {
		fmt.Fprintf(os.Stderr, "Error: %v\n", err)
		os.Exit(1)
	}

	failed := 0
	for name := range config.Tools {
		if err := toolsInstall(name, force); err != nil {
			fmt.Fprintf(os.Stderr, "Failed to install %s: %v\n", name, err)
			failed++
		}
	}

	if failed == 0 {
		fmt.Println("All tools installed!")
	} else {
		fmt.Printf("%d tool(s) failed to install\n", failed)
		os.Exit(1)
	}
}

func toolsCheck(autoInstall bool) error {
	config, err := loadToolsConfig()
	if err != nil {
		return err
	}

	var missing []string
	for name, tool := range config.Tools {
		if !tool.Required {
			continue
		}
		if _, err := findBinary(name); err != nil {
			missing = append(missing, name)
		}
	}

	if len(missing) == 0 {
		fmt.Println("All required tools are available.")
		return nil
	}

	fmt.Printf("Missing required tools: %s\n", strings.Join(missing, ", "))

	if autoInstall {
		fmt.Println("Auto-installing missing tools...")
		for _, name := range missing {
			if err := toolsInstall(name, false); err != nil {
				fmt.Fprintf(os.Stderr, "Failed to install %s: %v\n", name, err)
			}
		}
	} else {
		fmt.Println("Run 'dcx tools install --all' to install them.")
		return fmt.Errorf("missing required tools")
	}

	return nil
}

// downloadFile makes up to attempts downloads of url, each within timeout.
func downloadFile(url, dest string, timeout time.Duration, attempts int) error {
	client := &http.Client{Timeout: timeout}
	for attempt := 1; ; attempt++ {
		err := download(client, url, dest)
		if err == nil || attempt >= attempts {
			return err
		}
		fmt.Fprintf(os.Stderr, "  Attempt %d/%d failed: %v\n", attempt, attempts, err)
		time.Sleep(time.Second)
	}
}

func download(client *http.Client, url, dest string) error {
	resp, err := client.Get(url)
	if err != nil {
		return err
	}
	defer resp.Body.Close()

	if resp.StatusCode != 200 {
		return fmt.Errorf("HTTP %d: %s", resp.StatusCode, resp.Status)
	}

	return writeFile(dest, 0644, resp.Body)
}

// writeFile replaces dest with the content of src. On any failure, including
// content larger than maxFileSize, dest is left as it was.
func writeFile(dest string, perm os.FileMode, src io.Reader) (err error) {
	tmp, err := os.CreateTemp(filepath.Dir(dest), filepath.Base(dest)+".tmp-*")
	if err != nil {
		return err
	}
	defer func() {
		if err != nil {
			tmp.Close()
			os.Remove(tmp.Name())
		}
	}()

	switch _, err = io.CopyN(tmp, src, maxFileSize+1); {
	case err == nil:
		return fmt.Errorf("%s exceeds %d bytes", filepath.Base(dest), maxFileSize)
	case !errors.Is(err, io.EOF):
		return err
	}
	if err = tmp.Chmod(perm); err != nil {
		return err
	}
	if err = tmp.Close(); err != nil {
		return err
	}
	return os.Rename(tmp.Name(), dest)
}

func verifyChecksum(path, expected string) error {
	f, err := os.Open(path)
	if err != nil {
		return err
	}
	defer f.Close()

	hash := sha256.New()
	if _, err := io.Copy(hash, f); err != nil {
		return err
	}
	if actual := hex.EncodeToString(hash.Sum(nil)); actual != expected {
		return fmt.Errorf("checksum mismatch for %s: got %s, want %s", filepath.Base(path), actual, expected)
	}
	return nil
}

func extractFromTarGz(archive, binaryName, dest string) error {
	f, err := os.Open(archive)
	if err != nil {
		return err
	}
	defer f.Close()

	gzr, err := gzip.NewReader(f)
	if err != nil {
		return err
	}
	defer gzr.Close()

	tr := tar.NewReader(gzr)

	for {
		header, err := tr.Next()
		if err == io.EOF {
			break
		}
		if err != nil {
			return err
		}

		// Skip directories
		if header.Typeflag != tar.TypeReg {
			continue
		}

		// Find the binary - check various naming patterns
		baseName := filepath.Base(header.Name)
		if matchesBinaryName(baseName, binaryName) {
			return writeFile(dest, 0755, tr)
		}
	}

	return fmt.Errorf("binary %s not found in archive", binaryName)
}

func extractFromZip(archive, binaryName, dest string) error {
	r, err := zip.OpenReader(archive)
	if err != nil {
		return err
	}
	defer r.Close()

	for _, f := range r.File {
		if f.FileInfo().IsDir() {
			continue
		}

		baseName := filepath.Base(f.Name)
		if matchesBinaryName(baseName, binaryName) {
			rc, err := f.Open()
			if err != nil {
				return err
			}
			defer rc.Close()
			return writeFile(dest, 0755, rc)
		}
	}

	return fmt.Errorf("binary %s not found in archive", binaryName)
}

// matchesBinaryName checks if a filename matches the expected binary name
// Handles patterns like: gum, gum_0.14.5, yq_linux_amd64, sg, etc.
func matchesBinaryName(filename, binaryName string) bool {
	// Exact match
	if filename == binaryName || filename == binaryName+".exe" {
		return true
	}

	// Starts with binary name followed by underscore or hyphen
	if strings.HasPrefix(filename, binaryName+"_") || strings.HasPrefix(filename, binaryName+"-") {
		return true
	}

	// For yq specifically, handle yq_os_arch pattern
	if binaryName == "yq" && strings.HasPrefix(filename, "yq_") {
		return true
	}

	return false
}

func printToolsHelp() {
	fmt.Println(`Usage: dcx tools <command> [options]

Commands:
  list [format]      List tools (table, json, simple)
  install <tool>     Install a specific tool
  install --all      Install all configured tools
  fetch <platform> <dir> [tool...]
                     Download tools for any platform into a directory
  check              Check if required tools are available
  check --auto       Check and auto-install missing tools
  help               Show this help

Examples:
  dcx tools list
  dcx tools install gum
  dcx tools install --all
  dcx tools check --auto`)
}
