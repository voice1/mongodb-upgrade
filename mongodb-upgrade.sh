#!/bin/bash

# THE SOFTWARE IS PROVIDED “AS IS”, WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, 
# INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A 
# PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT 
# HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF 
# CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE 
# OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.


# MongoDB Upgrade Script: 4.4 -> 5.0 -> 6.0 -> 7.0 -> 8.0
# Prepares system for Debian 13 upgrade
# Author: VOICE1 LLC
# Date: 2024

set -euo pipefail

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m' # No Color

# Logging functions
log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[SUCCESS]${NC} $1"
}

log_warning() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
}

# Check if running as root
if [[ $EUID -ne 0 ]]; then
   log_error "This script must be run as root"
   exit 1
fi

# Create backup directory
BACKUP_DIR="/var/backups/mongodb_upgrade_$(date +%Y%m%d_%H%M%S)"
mkdir -p "$BACKUP_DIR"
log_info "Backup directory: $BACKUP_DIR"

# Function to backup MongoDB data
backup_mongodb() {
    local version=$1
    log_info "Creating backup of MongoDB $version data..."
    
    if systemctl is-active --quiet mongod; then
        mongodump --out="$BACKUP_DIR/mongodump_${version}" 2>&1 | tee -a "$BACKUP_DIR/backup.log"
        
        # Also backup config files
        cp /etc/mongod.conf "$BACKUP_DIR/mongod.conf.${version}" 2>/dev/null || true
        cp -r /etc/apt/sources.list.d/mongodb* "$BACKUP_DIR/" 2>/dev/null || true
        
        log_success "Backup completed: $BACKUP_DIR/mongodump_${version}"
    else
        log_warning "MongoDB service not running, skipping backup"
    fi
}

# Function to get installed MongoDB major version
get_installed_version() {
    if command -v mongod &> /dev/null; then
        local version=$(mongod --version | grep "db version" | grep -oP 'v\K[0-9]+\.[0-9]+' | head -1)
        echo "$version"
    else
        echo "none"
    fi
}

# Function to check MongoDB version
check_mongodb_version() {
    if systemctl is-active --quiet mongod; then
        mongod --version | head -n1
    else
        log_warning "MongoDB is not running"
        mongod --version | head -n1 || echo "MongoDB not installed"
    fi
}

# Function to get Feature Compatibility Version
get_fcv() {
    if systemctl is-active --quiet mongod; then
        mongosh --quiet --eval "db.adminCommand({ getParameter: 1, featureCompatibilityVersion: 1 }).featureCompatibilityVersion.version" 2>/dev/null || echo "unknown"
    else
        echo "service_not_running"
    fi
}

# Function to set Feature Compatibility Version
set_fcv() {
    local fcv=$1
    log_info "Setting Feature Compatibility Version to $fcv..."
    
    # MongoDB 7.0 and 8.0 require explicit confirmation
    if [ "$fcv" == "7.0" ] || [ "$fcv" == "8.0" ]; then
        log_warning "MongoDB $fcv FCV upgrade is irreversible without support assistance"
        mongosh --quiet --eval "db.adminCommand({ setFeatureCompatibilityVersion: '$fcv', confirm: true })" admin
    else
        mongosh --quiet --eval "db.adminCommand({ setFeatureCompatibilityVersion: '$fcv' })" admin
    fi
    
    if [ $? -eq 0 ]; then
        log_success "FCV set to $fcv"
        sleep 5
    else
        log_error "Failed to set FCV to $fcv"
        exit 1
    fi
}

# Function to upgrade to a specific MongoDB version
upgrade_to_version() {
    local version=$1
    log_info "===== Upgrading MongoDB to version $version ====="
    
    # Stop MongoDB
    log_info "Stopping MongoDB service..."
    systemctl stop mongod || true
    sleep 3
    
    # Remove old repository
    rm -f /etc/apt/sources.list.d/mongodb-org-*.list
    
    # Add GPG key for new version
    log_info "Adding MongoDB $version GPG key..."
    curl -fsSL https://pgp.mongodb.com/server-${version}.asc | \
        gpg --dearmor -o /usr/share/keyrings/mongodb-server-${version}.gpg
    
    # Determine which Debian repository to use
    # MongoDB 5.0 and 6.0 only have packages for Debian 10 (buster)
    # MongoDB 7.0+ officially supports Debian 12 (bookworm)
    local debian_release
    if [ "$version" = "5.0" ] || [ "$version" = "6.0" ]; then
        debian_release="buster"
        log_warning "Using Debian 10 (buster) repository for MongoDB $version (no bookworm packages available)"
    else
        debian_release="bookworm"
    fi
    
    # Add repository
    log_info "Adding MongoDB $version repository (${debian_release})..."
    echo "deb [signed-by=/usr/share/keyrings/mongodb-server-${version}.gpg] http://repo.mongodb.org/apt/debian ${debian_release}/mongodb-org/${version} main" | \
        tee /etc/apt/sources.list.d/mongodb-org-${version}.list
    
    # Update package list
    log_info "Updating package lists..."
    apt-get update
    
    # Check what packages are available
    log_info "Checking available MongoDB $version packages..."
    apt-cache policy mongodb-org 2>&1 | head -20 || log_warning "Could not check mongodb-org policy"
    
    # Remove old packages to avoid conflicts
    log_info "Removing old MongoDB packages to avoid conflicts..."
    DEBIAN_FRONTEND=noninteractive apt-get remove -y \
        mongodb-org \
        mongodb-org-server \
        mongodb-org-shell \
        mongodb-org-mongos \
        mongodb-org-tools \
        mongodb-org-database \
        mongodb-org-database-tools-extra \
        mongodb-database-tools 2>/dev/null || true
    
    # Clean up
    apt-get autoremove -y
    apt-get autoclean
    
    # Install MongoDB version - note package names differ slightly by version
    log_info "Installing MongoDB $version packages..."
    if [ "$version" = "5.0" ] || [ "$version" = "6.0" ]; then
        # For 5.0 and 6.0, install without version pinning first
        DEBIAN_FRONTEND=noninteractive apt-get install -y \
            mongodb-org \
            mongodb-org-server \
            mongodb-org-shell \
            mongodb-org-mongos \
            mongodb-org-tools || {
                log_error "Failed to install MongoDB $version packages"
                log_error "Trying alternative installation method..."
                DEBIAN_FRONTEND=noninteractive apt-get install -y mongodb-org
            }
    else
        # For 7.0+, use version pinning
        DEBIAN_FRONTEND=noninteractive apt-get install -y \
            mongodb-org=${version}.* \
            mongodb-org-server=${version}.* \
            mongodb-org-shell=${version}.* \
            mongodb-org-mongos=${version}.* \
            mongodb-org-tools=${version}.* || {
                log_error "Failed to install with version pinning, trying without..."
                DEBIAN_FRONTEND=noninteractive apt-get install -y mongodb-org
            }
    fi
    
    # Verify installation
    log_info "Verifying installed packages..."
    dpkg -l | grep mongodb-org
    
    # Start MongoDB
    log_info "Starting MongoDB service..."
    systemctl daemon-reload
    systemctl enable mongod
    systemctl start mongod
    sleep 5
    
    # Check if service is running
    if systemctl is-active --quiet mongod; then
        log_success "MongoDB $version service is running"
    else
        log_error "MongoDB $version service failed to start"
        log_error "Checking logs..."
        journalctl -u mongod -n 50 --no-pager
        systemctl status mongod --no-pager
        exit 1
    fi
    
    # Verify version
    local installed_version=$(mongod --version | head -n1)
    log_info "Installed version: $installed_version"
    
    # Wait for MongoDB to be ready
    log_info "Waiting for MongoDB to be ready..."
    local retries=30
    while [ $retries -gt 0 ]; do
        if mongosh --quiet --eval "db.adminCommand('ping')" &>/dev/null; then
            log_success "MongoDB is ready"
            break
        fi
        retries=$((retries-1))
        sleep 2
    done
    
    if [ $retries -eq 0 ]; then
        log_error "MongoDB failed to become ready"
        log_error "Checking MongoDB logs..."
        tail -50 /var/log/mongodb/mongod.log 2>/dev/null || journalctl -u mongod -n 50 --no-pager
        exit 1
    fi
}

# Main upgrade process
main() {
    log_info "Starting MongoDB upgrade process..."
    log_info "Current system: $(lsb_release -d | cut -f2)"
    
    # Check current installed version
    local current_version=$(get_installed_version)
    log_info "Current installed MongoDB version: $current_version"
    
    # Check current running version
    log_info "Current MongoDB version details:"
    check_mongodb_version
    
    # Get current FCV if MongoDB is running
    local current_fcv=$(get_fcv)
    log_info "Current Feature Compatibility Version: $current_fcv"
    
    # Determine upgrade path based on current version
    local upgrade_path=()
    local upgrade_description=""
    
    case "$current_version" in
        "4.4")
            upgrade_description="4.4 → 5.0 → 6.0 → 7.0 → 8.0"
            upgrade_path=("5.0" "6.0" "7.0" "8.0")
            ;;
        "5.0")
            upgrade_description="5.0 → 6.0 → 7.0 → 8.0"
            upgrade_path=("6.0" "7.0" "8.0")
            # Ensure FCV is set to 5.0 before continuing
            if [ "$current_fcv" != "5.0" ]; then
                log_warning "FCV not set to 5.0, setting it now..."
                set_fcv "5.0"
            fi
            ;;
        "6.0")
            upgrade_description="6.0 → 7.0 → 8.0"
            upgrade_path=("7.0" "8.0")
            # Ensure FCV is set to 6.0 before continuing
            if [ "$current_fcv" != "6.0" ]; then
                log_warning "FCV not set to 6.0, setting it now..."
                set_fcv "6.0"
            fi
            ;;
        "7.0")
            upgrade_description="7.0 → 8.0"
            upgrade_path=("8.0")
            # Ensure FCV is set to 7.0 before continuing
            if [ "$current_fcv" != "7.0" ]; then
                log_warning "FCV not set to 7.0, setting it now..."
                set_fcv "7.0"
            fi
            ;;
        "8.0")
            log_success "MongoDB is already at version 8.0!"
            if [ "$current_fcv" != "8.0" ]; then
                log_info "Setting FCV to 8.0..."
                set_fcv "8.0"
            else
                log_success "FCV is already set to 8.0"
            fi
            log_info "No upgrade needed. System is ready for Debian 13 upgrade."
            exit 0
            ;;
        "none")
            log_error "MongoDB is not installed. Please install MongoDB 4.4 first."
            exit 1
            ;;
        *)
            log_error "Unsupported MongoDB version: $current_version"
            log_error "This script supports upgrading from versions 4.4, 5.0, 6.0, 7.0 to 8.0"
            exit 1
            ;;
    esac
    
    # Display upgrade plan and ask for confirmation
    log_info "===== UPGRADE PLAN ====="
    log_info "Upgrade path: $upgrade_description"
    log_info "Number of version upgrades: ${#upgrade_path[@]}"
    log_info "Estimated time: $((${#upgrade_path[@]} * 15)) minutes"
    log_info "Backups will be stored in: $BACKUP_DIR"
    echo ""
    log_warning "This upgrade will:"
    log_warning "  • Stop MongoDB service multiple times"
    log_warning "  • Upgrade through multiple major versions"
    log_warning "  • Set Feature Compatibility Versions (irreversible for 7.0+)"
    log_warning "  • Create backups at each stage"
    echo ""
    
    # Ask for confirmation
    read -p "Do you want to proceed with this upgrade? (yes/no): " -r
    echo
    if [[ ! $REPLY =~ ^[Yy][Ee][Ss]$ ]]; then
        log_info "Upgrade cancelled by user."
        exit 0
    fi
    
    log_success "Starting upgrade process..."
    
    # Create initial backup
    backup_mongodb "$current_version"
    
    # Ensure MongoDB 4.4 is at the latest patch version (only if starting from 4.4)
    if [ "$current_version" = "4.4" ]; then
        log_info "===== Ensuring MongoDB 4.4 is at latest patch version ====="
        apt-get update
        apt-get install -y --only-upgrade mongodb-org mongodb-org-server mongodb-org-shell mongodb-org-mongos mongodb-org-tools || true
    fi
    
    # Perform upgrades in sequence
    for version in "${upgrade_path[@]}"; do
        upgrade_to_version "$version"
        backup_mongodb "$version"
        set_fcv "$version"
        
        log_warning "Waiting 30 seconds for system stabilization..."
        sleep 30
    done
    
    # Final verification
    log_info "===== Final Verification ====="
    log_info "MongoDB version:"
    check_mongodb_version
    
    log_info "Feature Compatibility Version:"
    get_fcv
    
    log_info "Service status:"
    systemctl status mongod --no-pager
    
    log_success "===== MongoDB upgrade completed successfully! ====="
    log_info "Backups are stored in: $BACKUP_DIR"
    log_info ""
    log_info "Next steps:"
    log_info "1. Verify your applications work correctly with MongoDB 8.0"
    log_info "2. Monitor logs: journalctl -u mongod -f"
    log_info "3. Your system is now ready to upgrade to Debian 13"
    log_info ""
    log_info "To upgrade to Debian 13:"
    log_info "1. Update /etc/apt/sources.list to use 'trixie' repositories"
    log_info "2. Run: apt update && apt full-upgrade"
    log_info "3. Reboot after Debian upgrade completes"
}

# Run main function
main

exit 0
