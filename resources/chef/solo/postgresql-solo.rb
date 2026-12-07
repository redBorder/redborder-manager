cookbook_path '/var/chef/cookbooks'
data_bag_path '/var/chef/data/data_bag/'
log_level :info
log_location STDOUT
# No secrets in the install log
diff_disabled true
file_backup_path "/run/chef-backup"
