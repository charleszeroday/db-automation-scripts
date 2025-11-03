#!/bin/bash

# Exit immediately on error and pipe failures
set -e
set -o pipefail

# =============================================================================
# SCRIPT CONFIGURATION - ALL VARIABLES DEFINED AT THE TOP
# =============================================================================

# Directory and File Paths
SCRIPT_DIR="/home/$(whoami)/Laboratory Exercises/Lab8"
BACKUP_DIR="$SCRIPT_DIR"
LOG_FILE="/var/log/pg_backup.log"

# Database Configuration
DB_NAME="production_db"
DB_USER="postgres"

# Email Configuration
EMAIL_TO="dba-alerts@yourcompany.com"

# Backup Settings
RETENTION_DAYS=7
BACKUP_FAILED=0
TIMESTAMP=$(date '+%Y-%m-%d-%H%M%S')

# Backup Filenames
LOGICAL_BACKUP_FILE="$BACKUP_DIR/production_db_${TIMESTAMP}.dump"
PHYSICAL_BACKUP_FILE="$BACKUP_DIR/pg_base_backup_${TIMESTAMP}.tar.gz"

# =============================================================================
# FUNCTIONS
# =============================================================================

# Logging function
log_message() {
    echo "[$(date '+%Y-%m-%d %H:%M:%S')] $1" | tee -a "$LOG_FILE"
}

# Function to send email notifications
send_email() {
    local subject="$1"
    local body="$2"
    
    # For cron compatibility, we'll log email content
    log_message "EMAIL NOTIFICATION: $subject"
    log_message "EMAIL DETAILS: $body"
    
    # In production, uncomment below to send actual emails
    # echo "$body" | mail -s "$subject" "$EMAIL_TO"
}

# Cleanup function for unexpected exits
cleanup_on_exit() {
    if [ -n "$TEMP_BACKUP_DIR" ] && [ -d "$TEMP_BACKUP_DIR" ]; then
        sudo rm -rf "$TEMP_BACKUP_DIR" 2>/dev/null || true
    fi
}

# Set trap for cleanup
trap cleanup_on_exit EXIT

# =============================================================================
# MAIN BACKUP PROCESS
# =============================================================================

# Initialize logging
log_message "=== Starting PostgreSQL Backup Process ==="
log_message "Backup directory: $BACKUP_DIR"
log_message "Database: $DB_NAME"
log_message "Timestamp: $TIMESTAMP"

# Task 1: Full Logical Backup
log_message "Starting logical backup of $DB_NAME..."

if pg_dump -U "$DB_USER" -Fc "$DB_NAME" -f "$LOGICAL_BACKUP_FILE" 2>> "$LOG_FILE"; then
    FILE_SIZE=$(du -h "$LOGICAL_BACKUP_FILE" | cut -f1)
    log_message "Logical backup completed successfully: $LOGICAL_BACKUP_FILE (Size: $FILE_SIZE)"
else
    log_message "ERROR: Logical backup failed!"
    BACKUP_FAILED=1
fi

# Task 2: Physical Base Backup
log_message "Starting physical base backup..."

# Create temporary directory in /tmp
TEMP_BACKUP_DIR="/tmp/pg_basebackup_${TIMESTAMP}"

# Run pg_basebackup as postgres user
if sudo -u postgres pg_basebackup -D "$TEMP_BACKUP_DIR" -X fetch 2>> "$LOG_FILE"; then
    log_message "pg_basebackup completed, creating tar archive..."
    
    # Create tar archive and change ownership
    if sudo tar -czf "$PHYSICAL_BACKUP_FILE" -C "$TEMP_BACKUP_DIR" . 2>> "$LOG_FILE"; then
        sudo chown $(whoami):$(whoami) "$PHYSICAL_BACKUP_FILE"
        
        # Verify the backup file has content
        if [ -s "$PHYSICAL_BACKUP_FILE" ]; then
            FILE_SIZE=$(du -h "$PHYSICAL_BACKUP_FILE" | cut -f1)
            log_message "Physical backup SUCCESS: $PHYSICAL_BACKUP_FILE (Size: $FILE_SIZE)"
        else
            log_message "ERROR: Physical backup file is empty"
            BACKUP_FAILED=1
        fi
    else
        log_message "ERROR: Failed to create tar archive"
        BACKUP_FAILED=1
    fi
    
    # Clean up temporary directory
    sudo rm -rf "$TEMP_BACKUP_DIR"
    unset TEMP_BACKUP_DIR
else
    log_message "ERROR: pg_basebackup command failed"
    BACKUP_FAILED=1
fi

# =============================================================================
# ERROR HANDLING AND NOTIFICATION
# =============================================================================

if [ "$BACKUP_FAILED" -eq 1 ]; then
    log_message "Backup process failed - skipping upload and sending failure email"
    
    # Determine which backup failed
    FAILED_BACKUP=""
    if grep -q "ERROR: Logical backup failed!" "$LOG_FILE"; then
        FAILED_BACKUP="Logical backup (pg_dump) failed"
    fi
    if grep -q "ERROR: Physical backup failed!" "$LOG_FILE"; then
        if [ -n "$FAILED_BACKUP" ]; then
            FAILED_BACKUP="Both logical and physical backups failed"
        else
            FAILED_BACKUP="Physical backup (pg_basebackup) failed"
        fi
    fi
    
    # Prepare email content
    EMAIL_SUBJECT="FAILURE: PostgreSQL Backup Task"
    EMAIL_BODY="PostgreSQL backup process failed on $(date).\n\n"
    EMAIL_BODY+="Failed backup: $FAILED_BACKUP\n\n"
    EMAIL_BODY+="Last 15 lines from log:\n"
    EMAIL_BODY+="$(tail -15 "$LOG_FILE")\n\n"
    EMAIL_BODY+="Please check the complete log at: $LOG_FILE"
    
    send_email "$EMAIL_SUBJECT" "$EMAIL_BODY"
    exit 1
fi

log_message "Both backups completed successfully - proceeding to cloud upload"

# =============================================================================
# CLOUD UPLOAD TO GOOGLE DRIVE
# =============================================================================

log_message "Starting upload to Google Drive..."

# Upload both backup files to Google Drive
if rclone copy "$LOGICAL_BACKUP_FILE" gdrive_backups:/ 2>> "$LOG_FILE" && \
   rclone copy "$PHYSICAL_BACKUP_FILE" gdrive_backups:/ 2>> "$LOG_FILE"; then
    log_message "Cloud upload completed successfully"
    
    # Send success email
    EMAIL_SUBJECT="SUCCESS: PostgreSQL Backup and Upload"
    EMAIL_BODY="Successfully created and uploaded backup files:\n"
    EMAIL_BODY+="- $(basename "$LOGICAL_BACKUP_FILE")\n"
    EMAIL_BODY+="- $(basename "$PHYSICAL_BACKUP_FILE")\n\n"
    EMAIL_BODY+="Backup completed at: $(date)"
    
    send_email "$EMAIL_SUBJECT" "$EMAIL_BODY"
    
    # =============================================================================
    # LOCAL CLEANUP
    # =============================================================================
    
    log_message "Starting cleanup of backups older than $RETENTION_DAYS days..."
    DELETED_LOGICAL=$(find "$BACKUP_DIR" -name "production_db_*.dump" -mtime +$RETENTION_DAYS -delete -print 2>> "$LOG_FILE" | wc -l)
    DELETED_PHYSICAL=$(find "$BACKUP_DIR" -name "pg_base_backup_*.tar.gz" -mtime +$RETENTION_DAYS -delete -print 2>> "$LOG_FILE" | wc -l)
    log_message "Cleanup completed: $DELETED_LOGICAL logical backups and $DELETED_PHYSICAL physical backups removed"
    
else
    log_message "ERROR: Cloud upload failed!"
    
    # Send upload failure email
    EMAIL_SUBJECT="FAILURE: PostgreSQL Backup Upload"
    EMAIL_BODY="Backups were created locally but failed to upload to Google Drive.\n"
    EMAIL_BODY+="Check rclone configuration and logs.\n\n"
    EMAIL_BODY+="Local backup files:\n"
    EMAIL_BODY+="- $LOGICAL_BACKUP_FILE\n"
    EMAIL_BODY+="- $PHYSICAL_BACKUP_FILE"
    
    send_email "$EMAIL_SUBJECT" "$EMAIL_BODY"
    exit 1
fi

log_message "=== PostgreSQL Backup Process Completed Successfully ==="
