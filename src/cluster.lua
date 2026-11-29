-- Queries cluster/worker state.
-----------------------------------------------------------------
-- Imports.
-----------------------------------------------------------------
local config = require( 'config' )
local ru = require( 'redis-util' )
local farm = require( 'farm' )
local keys = require( 'keys' )

local json = require( 'moon.json' )
local str = require( 'moon.str' )

-----------------------------------------------------------------
-- Aliases.
-----------------------------------------------------------------
local WorkerCount = assert( farm.WorkerCount )

local format = assert( string.format )
local insert = assert( table.insert )
local sort = assert( table.sort )

-----------------------------------------------------------------
-- Globals.
-----------------------------------------------------------------
str.enable_string_injections()

-----------------------------------------------------------------
-- Implementation.
-----------------------------------------------------------------
local function query_cluster_state( cxn, opts )
  assert( cxn )
  opts = opts or {}
  opts.exclude_workers = opts.exclude_workers or false
  local state = {}
  local nodes = {}
  state.nodes = nodes

  -- First get a list of all nodes just from the node manager ad-
  -- vertisements. This will ensure that nodes with no workers
  -- will be picked up. However, if a node has a worker running
  -- but not a manager running (sometimes done during local test-
  -- ing) the node will still get picked up when iterating
  -- through the workers below.
  local node_keys = cxn:keys( (keys.node_manager_advertisement(
                                  '*' )) )
  sort( node_keys )
  for _, key in ipairs( node_keys ) do
    local _, _, node, _, _ = key:tsplit( ':' )
    nodes[node] = { workers={},
                    host=assert( cxn:hgetall( key ) ) }
  end

  -- Now get all workers.
  local worker_keys = cxn:keys( (keys.worker_advertisement( '*',
                                                            '*' )) )
  sort( worker_keys )
  for _, key in ipairs( worker_keys ) do
    local _, _, node, pid = key:tsplit( ':' )
    nodes[node] = nodes[node] or {}
    nodes[node].workers = nodes[node].workers or {}
    if opts.exclude_workers then goto continue end
    local tbl = cxn:hgetall( key )
    -- This catches races that happen when we flushdb and the key
    -- we're querying disappears before the above hgetall query.
    if not tbl or not tbl.from then goto continue end
    local _, from_port = assert( tbl.from ):tsplit( ':' )
    local worker = {
      pid=tonumber( pid ),
      task=assert( tbl.task ),
      listen=assert( tbl.listen ),
      status=assert( tbl.status ),
      from_port=assert( from_port ),
    }
    insert( nodes[node].workers, worker )
    ::continue::
  end
  state.distributor_queue_size = cxn:llen(
                                     (keys.remote_distributor_queue()) )
  state.preprocess_queue_size = 0
  state.hosts_queue_size = 0
  state.mem_total_gb = 0
  state.mem_used_gb = 0
  state.mem_percent_used = 0
  state.core_count = 0
  state.eligible_core_count = 0 -- nodes only doing remote comp.
  state.active_core_count = 0
  state.eligible_active_core_count = 0
  state.cores_percent_used = 0
  state.eligible_cores_percent_used = 0
  state.worker_deaths = 0
  state.compile_queue_size = cxn:llen(
                                 (keys.remote_global_queue()) )
  state.active_worker_count = 0
  state.local_active_worker_count = 0
  state.worker_count = 0
  state.local_worker_count = 0
  local function number( from )
    if not from then return 0 end
    if from == '' then return 0 end
    local num = tonumber( from )
    return assert( num, format( 'invalid number: "%s"', from ) )
  end
  for name, node in pairs( nodes ) do
    local node_telemetry = cxn:hgetall(
                               (keys.node_telemetry( name )) )
    node_telemetry = node_telemetry or {}
    node_telemetry.cores_total = node_telemetry.cores_total or 1
    node_telemetry.cores_percent_used =
        node_telemetry.cores_percent_used or 0
    node.mem_total_gb =
        number( node_telemetry.mem_total_gb or 0 )
    node.mem_percent_used = number(
                                node_telemetry.mem_percent_used or
                                    0 )
    node.mem_used_gb = node.mem_total_gb * node.mem_percent_used
    node.core_count = number( node_telemetry.cores_total )
    node.cores_percent_used = number(
                                  node_telemetry.cores_percent_used or
                                      0 )
    node.active_core_count = node.core_count *
                                 node.cores_percent_used
    local function get_count( label )
      local key = keys.worker_presence_set( name, label )
      return number( cxn:scard( key ) or 0 )
    end
    node.worker_count = get_count( 'workers_count' )
    node.active_worker_count = get_count( 'workers_active' )
    node.local_worker_count = get_count( 'workers_local' )
    node.local_active_worker_count = get_count(
                                         'workers_active_local' )
    node.eligible_core_count = assert( node.core_count )
    node.eligible_active_core_count = assert(
                                          node.eligible_core_count )
    if node.local_worker_count > 0 and node.worker_count ==
        node.local_worker_count then
      -- We have a node that is only being used for local prepro-
      -- cessing.
      node.eligible_core_count = 0
      node.eligible_active_core_count = 0
    end

    local remote_target_count =
        WorkerCount( cxn, name, 'remote' ):get()
    local local_target_count =
        WorkerCount( cxn, name, 'local' ):get()
    node.target_count = {}
    node.target_count.remote = remote_target_count
    node.target_count['local'] = local_target_count

    node.local_queue_size =
        cxn:llen( (keys.local_queue( name )) )
    node.remote_queue_size = cxn:llen(
                                 (keys.remote_host_queue( name )) )
    node.update_pending = cxn:get( keys.update_node( name ) ) and
                              true or false
    state.preprocess_queue_size =
        state.preprocess_queue_size + node.local_queue_size
    state.hosts_queue_size = state.hosts_queue_size +
                                 node.remote_queue_size
    node.worker_deaths = tonumber( cxn:get(
                                       (keys.node_worker_deaths(
                                           name )) ) ) or 0
    state.worker_deaths = state.worker_deaths +
                              node.worker_deaths
    state.active_worker_count = state.active_worker_count +
                                    node.active_worker_count
    state.local_active_worker_count =
        state.local_active_worker_count +
            node.local_active_worker_count
    state.worker_count = state.worker_count + node.worker_count
    state.local_worker_count = state.local_worker_count +
                                   node.local_worker_count
    state.core_count = state.core_count + node.core_count
    state.eligible_core_count = state.eligible_core_count +
                                    node.eligible_core_count
    state.active_core_count = state.active_core_count +
                                  node.core_count *
                                  node.cores_percent_used
    state.eligible_active_core_count =
        state.eligible_active_core_count +
            node.eligible_core_count * node.cores_percent_used
    state.mem_total_gb = state.mem_total_gb + node.mem_total_gb
    state.mem_used_gb = state.mem_used_gb + node.mem_used_gb
  end
  if state.core_count > 0 then
    state.cores_percent_used = state.active_core_count /
                                   state.core_count
  end
  if state.eligible_core_count > 0 then
    state.eligible_cores_percent_used =
        state.eligible_active_core_count /
            state.eligible_core_count
  end
  if state.mem_used_gb > 0 then
    state.mem_percent_used = state.mem_used_gb /
                                 state.mem_total_gb
  end
  state.large_compile_times = cxn:zrevrange(
                                  (keys.compiletimes()), 0,
                                  config.distributor
                                      .TOP_COMPILE_TIME_COUNT )
  return state
end

local function print_cluster_state( opts )
  local cxn<close> = assert( ru.connect() )
  local state = assert( query_cluster_state( cxn, opts ) )
  print( json.tostring_pretty( state ) )
end

-- Queries the minimum amount needed for the distributor job to
-- operate.
local function distributor_info( cxn )
  assert( cxn )

  local state = {}
  local nodes = {}
  state.nodes = nodes

  -- Get the list of nodes from two places: node advertisement
  -- and worker advertisement. That way we get nodes that have no
  -- workers and nodes with workers but no node manager.
  local node_keys = cxn:keys( (keys.node_manager_advertisement(
                                  '*' )) )
  sort( node_keys )
  for _, key in ipairs( node_keys ) do
    local _, _, node, _, _ = key:tsplit( ':' )
    nodes[node] = {}
  end

  -- Now get all workers.
  local worker_keys = cxn:keys( (keys.worker_advertisement( '*',
                                                            '*' )) )
  sort( worker_keys )
  for _, key in ipairs( worker_keys ) do
    local _, _, node, _ = key:tsplit( ':' )
    nodes[node] = nodes[node] or {}
  end
  local function number( from )
    if not from then return 0 end
    if from == '' then return 0 end
    local num = tonumber( from )
    return assert( num, format( 'invalid number: "%s"', from ) )
  end
  for name, node in pairs( nodes ) do
    local node_telemetry = cxn:hgetall(
                               (keys.node_telemetry( name )) )
    node_telemetry = node_telemetry or {}
    local function get_count( label )
      local key = keys.worker_presence_set( name, label )
      return number( cxn:scard( key ) or 0 )
    end
    node.worker_count = get_count( 'workers_count' )
    node.active_worker_count = get_count( 'workers_active' )
    node.local_worker_count = get_count( 'workers_local' )
    node.local_active_worker_count = get_count(
                                         'workers_active_local' )
    node.remote_queue_size = cxn:llen(
                                 (keys.remote_host_queue( name )) )
  end
  state.large_compile_times = cxn:zrevrange(
                                  (keys.compiletimes()), 0,
                                  config.distributor
                                      .TOP_COMPILE_TIME_COUNT )
  return state
end

-- Queries the minimum amount needed in order to detect the
-- number of total workers when initiating a build.
local function concurrency_info( cxn )
  assert( cxn )
  local state = {}

  local function number( from )
    if not from then return 0 end
    if from == '' then return 0 end
    local num = tonumber( from )
    return assert( num, format( 'invalid number: "%s"', from ) )
  end
  local key = keys.global_remote_worker_presence_set()
  state.remote_worker_count = number( cxn:scard( key ) or 0 )
  return state
end

local function print_concurrency_info()
  local cxn<close> = assert( ru.connect() )
  local info = assert( concurrency_info( cxn ) )
  print( json.tostring_pretty( info ) )
end

-----------------------------------------------------------------
-- Finished.
-----------------------------------------------------------------
return {
  query_cluster_state=query_cluster_state,
  print_cluster_state=print_cluster_state,
  distributor_info=distributor_info,
  concurrency_info=concurrency_info,
  print_concurrency_info=print_concurrency_info,
}
