require 'chef'

def logit(text)
  printf("%s\n", text)
end

def get_stty_columns
  # tput fails without $TERM (cron, ssh without tty)
  columns = ENV['TERM'] ? `tput cols 2>/dev/null`.to_i : 0
  columns > 0 ? columns : 120
end

def title_ok(text, colorless, quiet)
  unless quiet
    columns =  get_stty_columns
    if colorless
      logit("#" * columns)
      printf(" %s\n", text)
      logit("#" * columns)
    else
      logit("\e[36m" + "#" * columns)
      printf("\e[34m %s\e[36m\n", text)
      logit("#" * columns + "\e[0m")
    end
  end
end

def subtitle(text, colorless, quiet)
  unless quiet
    logit("")
    if colorless
      logit(text)
    else
      logit("\e[1m#{text}\e[0m")
    end
  end
end

def print_ok(text="", colorless, quiet)
  unless quiet
    columns =  get_stty_columns
    printf("%s%*c", text, [columns - 8 - text.size, 1].max, ' ')
    if colorless
      printf("[  OK  ]\n")
    else
      printf("[ \e[32m OK \e[0m ]\n")
    end
  end
end

def print_error(text="", colorless, quiet)
  unless quiet
    columns =  get_stty_columns
    printf("%s%*c", text, [columns - 8 - text.size, 1].max, ' ')
    if colorless
      printf("[FAILED]\n")
    else
      printf("[\e[31mFAILED\e[0m]\n")
    end
  end
end

def execute_command_on_node(node, command)
  `/usr/lib/redborder/bin/rb_manager_utils.sh -e -n #{node} -s "#{command}"`
end

def get_consul_members
  nodes = []
  uri = URI.parse("http://localhost:8500/v1/agent/members")
  response = Net::HTTP.get_response(uri)
  if response.code == "200"
    ret = JSON.parse(response.body)
    ret.map { |member| nodes << member["Name"]}
  end
  nodes
end

def get_node(node_name)
  Chef::Config.from_file("/etc/chef/client.rb")
  Chef::Config[:client_key] = "/etc/chef/client.pem"
  Chef::Config[:http_retry_count] = 5
  node = Chef::Node.load(node_name)
end

# Services enabled in the node (redborder.services lists disabled ones too, as false)
def get_enabled_services(node_name)
  services = get_node(node_name).attributes['redborder']['services'] || {}
  services.select { |_service, enabled| enabled == true }.keys
end

def get_nodes_with_service(service=nil)
  members = get_consul_members
  nodes = []

  if service.nil?
    nodes = members
  else
    members.each do |node|
      nodes.push(node) if get_enabled_services(node).include? service
    end
  end
  nodes
end

def get_service_status(service,node)
  service_status = 1

  if ["barnyard","snort"].include? service
    #TODO
  else
    service_state = execute_command_on_node(node,"systemctl show #{service} -p ActiveState")
    service_state = service_state.gsub("ActiveState=","").gsub("\n","")
    service_status = 0 if service_state == "active"
  end
  service_status
end

def print_service_status(service, node, status, colorless, quiet)

  if status == 0
    print_ok(text="  #{service} on node #{node}", colorless, quiet)
  else
    print_error(text="  #{service} is not running on #{node} and it should.", colorless, quiet)
  end
end

def print_command_output(output, return_value, colorless, quiet)
  if return_value == 0
    print_ok(text="  " + output, colorless, quiet)
  else
    print_error(text="  " + output, colorless, quiet)
  end
end

