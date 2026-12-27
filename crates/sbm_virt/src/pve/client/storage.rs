//! A PVE host's storages and network interfaces: listing them, and the
//! changes [`crate::resource::Change`] names.
//!
//! A storage is cluster configuration (`/storage`), limited to the node it
//! was made on; a volume and a bridge are a node's. Network changes wait in
//! the node's `interfaces.new` until [`Change::NetworkApply`].
//!
//! **What carries the node's management traffic is never changed.** The
//! API does not say which interface a client is connected through, so the
//! caller passes what the node itself said ([`LiveNet`], from
//! [`super::super::net::LIVE_NET_SCRIPT`] run on it); without that, every
//! interface with an address is protected.

use std::collections::{BTreeMap, BTreeSet};
use std::sync::{Mutex, MutexGuard, PoisonError};

use futures_util::StreamExt;
use serde_json::Value;

use super::{Client, guest_path};
use crate::error::{Detail, Error, ErrorKind, Result};
use crate::model::{Guest, HostKind};
use crate::pve::http::{Body, Method};
use crate::pve::net::{self, LiveNet};
use crate::pve::{form, resources, seg};
use crate::resource::{self, Change, GuestRef, Issue, Listing, Network, NetworkChanges, Pool, Volume};

/// How many requests a listing keeps in flight: import images sized, guest
/// configurations read for their NICs.
const CONCURRENCY: usize = 4;

/// What guests' configurations say of who uses what, by its name.
pub(super) type Users = BTreeMap<String, Vec<GuestRef>>;

/// Something read, and the first refusal by a guest whose configuration this
/// account may not read, whose node does not answer, or that PVE answered
/// oddly. A listing leaves such a guest out. Nothing is taken away on the
/// strength of a list with one left out: it might be from under that guest.
pub(super) type Unsure<T> = (T, Option<Error>);

fn locked<T>(m: &Mutex<T>) -> MutexGuard<'_, T> {
    m.lock().unwrap_or_else(PoisonError::into_inner)
}

impl Client {
    /// `(online, offline)` cluster nodes, sorted by name.
    pub(super) async fn cluster_nodes(&self) -> Result<(Vec<String>, Vec<String>)> {
        let data = self.call(Method::Get, "/nodes", None, false).await?;
        let mut online = Vec::new();
        let mut offline = Vec::new();
        if let Some(list) = data.as_array() {
            for n in list {
                let Some(name) = resources::str_of(n.get("node")) else { continue };
                if n.get("status").and_then(Value::as_str) == Some("online") {
                    online.push(name);
                } else {
                    offline.push(name);
                }
            }
        }
        online.sort();
        offline.sort();
        Ok((online, offline))
    }

    /// The online nodes, by name.
    pub(super) async fn online_nodes(&self) -> Result<Vec<String>> {
        Ok(self.cluster_nodes().await?.0)
    }

    /// Every online node's storages. Where each is comes from the cluster's
    /// configuration, which needs `Datastore.Audit` on `/storage`: without
    /// it the list is still there, only without paths.
    pub async fn storage_pools(&self) -> Result<Vec<Pool>> {
        let config = match self.call(Method::Get, "/storage", None, false).await {
            Ok(Value::Array(c)) => c,
            Ok(_) => Vec::new(),
            Err(e) if e.kind == ErrorKind::AuthFailed && e.status == Some(403) => Vec::new(),
            Err(e) => return Err(e),
        };
        let mut out = Vec::new();
        for node in self.online_nodes().await? {
            if let Value::Array(list) = self.call(Method::Get, &format!("/nodes/{}/storage", seg(&node)), None, false).await? {
                out.extend(resources::parse_storages(&node, &list, &config));
            }
        }
        Ok(out)
    }

    /// The volumes on `pool`, each with the guest that owns it where that
    /// guest exists, and the virtual size of each import image
    /// whose listing gives only its file's
    /// ([`resources::image_size_unknown`]) — what a new disk made from it
    /// must hold at least. One PVE will not size stays unknown.
    pub async fn volumes(&self, pool: &Pool) -> Result<Vec<Volume>> {
        Ok(self.volumes_read(pool, |_| true).await?.0)
    }

    /// [`Self::volumes`], and who has each volume `asked` is true of read
    /// from the guests' configurations where no guest it is named for is
    /// there: a request for each guest that reaches `pool`.
    async fn volumes_read(&self, pool: &Pool, asked: impl Fn(&Volume) -> bool) -> Result<Unsure<Vec<Volume>>> {
        let (mut volumes, guests) = self.volumes_listed(pool).await?;
        let orphan = |v: &Volume| v.users.is_empty() && matches!(v.content.as_deref(), Some("images" | "rootdir")) && asked(v);
        let mut unread = None;
        if volumes.iter().any(orphan) {
            let mut users;
            (users, unread) = self.volume_users(pool, &guests).await?;
            for v in volumes.iter_mut().filter(|v| orphan(v)) {
                v.users = users.remove(&v.id).unwrap_or_default();
            }
        }
        Ok((volumes, unread))
    }

    /// The volumes on `pool`, each with the guest it is named for where that
    /// guest exists, and the cluster's guests.
    pub(super) async fn volumes_listed(&self, pool: &Pool) -> Result<(Vec<Volume>, Vec<Guest>)> {
        if !pool.active {
            return Ok((Vec::new(), Vec::new()));
        }
        let path = storage_path(pool)?;
        let Value::Array(list) = self.call(Method::Get, &format!("{path}/content"), None, false).await? else {
            return Err(Error::detail(ErrorKind::InvalidResponse, Detail::InvalidData));
        };
        let mut volumes = resources::parse_content(&list);
        // The listing names each volume's owner by VMID, whether or not that
        // guest still exists: one that does not is an orphan, and deleting it
        // is how it goes.
        // Not a list is not "no guests": every volume would read as unused.
        let Value::Array(list) = self.call(Method::Get, "/cluster/resources?type=vm", None, false).await? else {
            return Err(Error::detail(ErrorKind::InvalidResponse, Detail::InvalidData));
        };
        let guests = resources::parse(&list, self.now()).guests;
        resources::owned_by(&mut volumes, &guests);
        let node = pool.node.clone().unwrap_or_default();
        let todo: Vec<usize> = (0..volumes.len())
            .filter(|&i| resources::image_size_unknown(volumes[i].content.as_deref(), volumes[i].format.as_deref()))
            .collect();
        let sizes: Vec<(usize, Option<u64>)> = futures_util::stream::iter(todo)
            .map(|i| {
                let id = volumes[i].id.clone();
                let node = node.clone();
                async move {
                    let storage = id.split(':').next().unwrap_or_default().to_owned();
                    let at = format!("/nodes/{}/storage/{}/content/{}", seg(&node), seg(&storage), seg(&id));
                    let size = self.call(Method::Get, &at, None, false).await.ok().and_then(|info| resources::uint(info.get("size")));
                    (i, size)
                }
            })
            .buffer_unordered(CONCURRENCY)
            .collect()
            .await;
        for (i, size) in sizes {
            if size.is_some() {
                volumes[i].capacity = size;
            }
        }
        Ok((volumes, guests))
    }

    /// Every online node's interfaces, with the guests whose NICs are on
    /// each bridge — read from each guest's configuration — and which may be
    /// changed at all. `live` is what the node this client is reached
    /// through says it is using; it describes that node only.
    pub async fn networks(&self, live: Option<&LiveNet>) -> Result<Vec<Network>> {
        Ok(self.networks_read(live).await?.0)
    }

    async fn networks_read(&self, live: Option<&LiveNet>) -> Result<Unsure<Vec<Network>>> {
        let mut unread = None;
        let guests = match self.call(Method::Get, "/cluster/resources?type=vm", None, false).await? {
            Value::Array(list) => resources::parse(&list, self.now()).guests,
            _ => {
                unread = Some(Error::detail(ErrorKind::InvalidResponse, Detail::InvalidData));
                Vec::new()
            }
        };
        let mut out = Vec::new();
        for node in self.online_nodes().await? {
            let Value::Array(raw) = self.call(Method::Get, &format!("/nodes/{}/network", seg(&node)), None, false).await? else {
                continue;
            };
            let on_node = guests.iter().filter(|g| g.node.as_deref() == Some(&node));
            let (users, left_out) = self.config_users(on_node, resources::bridge_users).await?;
            unread = unread.or(left_out);
            let management = management(&node, &raw, live, &BTreeSet::new());
            out.extend(resources::parse_networks(&node, &raw, &users, &management));
        }
        Ok((out, unread))
    }

    /// Which of `guests` has each volume of `pool`, by their configurations:
    /// those on its node, as a storage that is not shared has volumes of the
    /// same names on another.
    pub(super) async fn volume_users(&self, pool: &Pool, guests: &[Guest]) -> Result<Unsure<Users>> {
        let reach = guests.iter().filter(|g| pool.shared == Some(true) || g.node == pool.node);
        self.volumes_of(reach).await
    }

    /// The volumes in each of `guests`' configurations. Not asked for those on
    /// a node that is off, which has PVE wait for it: they count as unread.
    pub(super) async fn volumes_of(&self, guests: impl Iterator<Item = &Guest>) -> Result<Unsure<Users>> {
        let online = self.online_nodes().await?;
        let (on, off): (Vec<&Guest>, Vec<&Guest>) = guests.partition(|g| g.node.as_ref().is_none_or(|n| online.contains(n)));
        let (users, unread) = self.config_users(on.into_iter(), resources::volume_users).await?;
        let left_out = || {
            let node = off.first()?.node.as_deref()?;
            Some(Error::msg(ErrorKind::ActionFailed, format!("node {node} is not online: which disks its guests have cannot be read")))
        };
        Ok((users, unread.or_else(left_out)))
    }

    /// What `read` finds in each guest's configuration. A guest deleted since
    /// it was listed is passed over.
    pub(super) async fn config_users(
        &self,
        guests: impl Iterator<Item = &Guest>,
        read: fn(&Guest, &serde_json::Map<String, Value>) -> Users,
    ) -> Result<Unsure<Users>> {
        // Owned: a stream of futures borrowing a `&Guest` each is not `Send`
        // (rust-lang/rust#102211), and the caller's future must be.
        let owned: Vec<Guest> = guests.cloned().collect();
        // The nodes that did not answer: each request to one lasts until it is
        // given up, so the rest of its guests are not asked.
        let silent = &Mutex::new(BTreeSet::new());
        let found: Vec<Result<Unsure<Users>>> = futures_util::stream::iter(owned)
            .map(|guest| async move {
                let guest = &guest;
                let path = guest_path(guest)?;
                if locked(silent).contains(&guest.node) {
                    return Ok((Users::new(), None));
                }
                match self.call(Method::Get, &format!("{path}/config"), None, false).await {
                    Ok(Value::Object(config)) => Ok((read(guest, &config), None)),
                    Ok(_) => Ok((Users::new(), Some(Error::detail(ErrorKind::InvalidResponse, Detail::InvalidData)))),
                    // One deleted since it was listed ("Configuration file
                    // ... does not exist") uses nothing.
                    Err(e) if e.kind == ErrorKind::InvalidResponse && e.message.as_deref().is_some_and(|m| m.contains("does not exist")) => {
                        Ok((Users::new(), None))
                    }
                    Err(e) if e.kind == ErrorKind::Unreachable || e.status == Some(595) => {
                        locked(silent).insert(guest.node.clone());
                        Ok((Users::new(), Some(e)))
                    }
                    Err(e) if matches!(e.kind, ErrorKind::AuthFailed | ErrorKind::InvalidResponse) && e.status != Some(401) => {
                        Ok((Users::new(), Some(e)))
                    }
                    Err(e) => Err(e),
                }
            })
            .buffer_unordered(CONCURRENCY)
            .collect()
            .await;
        let mut users = Users::new();
        let mut unread = None;
        for of in found {
            let (of, refused) = of?;
            unread = unread.or(refused);
            for (name, refs) in of {
                users.entry(name).or_default().extend(refs);
            }
        }
        for list in users.values_mut() {
            list.sort_by_key(|r| r.vmid.unwrap_or(0));
        }
        Ok((users, unread))
    }

    /// Each online node's pending network configuration: the `changes` PVE
    /// puts beside the interfaces it lists.
    pub async fn network_changes(&self) -> Result<Vec<NetworkChanges>> {
        let mut out = Vec::new();
        for node in self.online_nodes().await? {
            let body = self.call_with(Method::Get, &format!("/nodes/{}/network", seg(&node)), None, false, true).await?;
            if let Some(diff) = body.get("changes").and_then(Value::as_str).filter(|d| !d.trim().is_empty()) {
                out.push(NetworkChanges { node, diff: diff.to_owned() });
            }
        }
        Ok(out)
    }

    /// Makes `change`, checked first against what the host lists now
    /// ([`resource::issue`]): a refused one is [`ErrorKind::Unsupported`]
    /// with [`Detail::Refused`], a name taken [`ErrorKind::Exists`].
    ///
    /// A node's network changes run one at a time: they all write the one
    /// pending file, and an apply or a revert running beside an edit would
    /// apply what its safety check never saw, or drop an edit just saved.
    pub async fn manage(&self, change: &Change, live: Option<&LiveNet>) -> Result<()> {
        let node = match change {
            Change::NetworkCreate { node, .. } => node.clone(),
            Change::NetworkApply { node } | Change::NetworkRevert { node } => Some(node.clone()),
            Change::NetworkEditBridge { network, .. } | Change::NetworkDelete { network } => {
                network.split_once('/').map(|(node, _)| node.to_owned())
            }
            _ => None,
        };
        let lock = node.map(|n| {
            self.net_changes
                .lock()
                .unwrap_or_else(|e| e.into_inner())
                .entry(n)
                .or_default()
                .clone()
        });
        let _held = match &lock {
            Some(l) => Some(l.lock().await),
            None => None,
        };
        self.manage_now(change, live).await.map_err(|e| self.manage_err(e))
    }

    async fn manage_now(&self, change: &Change, live: Option<&LiveNet>) -> Result<()> {
        let pools = if change.is_network() { Vec::new() } else { self.storage_pools().await? };
        let pool = change.pool().and_then(|id| pools.iter().find(|p| p.id == id));
        // What a refusal to say who uses it would be, for a change that takes
        // something away.
        let mut unread = None;
        let volumes = match (change, pool) {
            // A storage is the cluster's: turned off or removed, it is so on
            // every node, with what the guests there have on it. Offline nodes
            // cannot be verified so fail closed; for an inactive/disabled pool
            // on an online node, still check guest configs in `/etc/pve` so
            // unused disabled pools can be deleted while in-use ones stay safe.
            (Change::PoolSetActive { active: false, .. } | Change::PoolDelete { .. }, Some(p)) => {
                let (_, offline) = self.cluster_nodes().await?;
                if let Some(node) = offline.first() {
                    unread = unread.or_else(|| {
                        Some(Error::msg(
                            ErrorKind::ActionFailed,
                            format!("node {node} is not online: storage usage on it cannot be verified"),
                        ))
                    });
                }
                let shared = p.shared == Some(true);
                let mut all = Vec::new();
                let mut cluster_guests: Option<Vec<Guest>> = None;
                for o in pools.iter().filter(|o| if shared { o.id == p.id } else { o.name == p.name }) {
                    if !o.active {
                        if cluster_guests.is_none() {
                            let Value::Array(list) = self.call(Method::Get, "/cluster/resources?type=vm", None, false).await? else {
                                return Err(Error::detail(ErrorKind::InvalidResponse, Detail::InvalidData));
                            };
                            cluster_guests = Some(resources::parse(&list, self.now()).guests);
                        }
                        let prefix = format!("{}:", o.name);
                        let (users, left_out) = self.volume_users(o, cluster_guests.as_deref().unwrap_or(&[])).await?;
                        unread = unread.or(left_out);
                        for (volid, refs) in users {
                            if volid.starts_with(&prefix) && !refs.is_empty() {
                                all.push(Volume { id: volid, users: refs, ..Default::default() });
                            }
                        }
                        continue;
                    }
                    let (volumes, left_out) = self.volumes_read(o, |_| true).await?;
                    all.extend(volumes);
                    unread = unread.or(left_out);
                }
                all
            }
            (Change::VolumeCreate { .. }, Some(p)) => self.volumes_listed(p).await?.0,
            (Change::VolumeDelete { volume, .. }, Some(p)) => {
                let volumes;
                (volumes, unread) = self.volumes_read(p, |v| v.id == *volume).await?;
                volumes
            }
            _ => Vec::new(),
        };
        let networks = match change {
            Change::NetworkCreate { .. } | Change::NetworkEditBridge { .. } => self.networks(live).await?,
            Change::NetworkDelete { .. } => {
                let networks;
                (networks, unread) = self.networks_read(live).await?;
                networks
            }
            _ => Vec::new(),
        };
        if let Some(issue) = resource::issue(change, HostKind::Pve, Listing { pools: &pools, networks: &networks, volumes: &volumes }) {
            return Err(resource::refusal(issue));
        }
        if let Some(e) = unread {
            return Err(e);
        }
        let network = change.network().and_then(|id| networks.iter().find(|n| n.id == id));
        match change {
            Change::PoolCreate { name, pool_type, source, node, content, .. } => {
                let mut fields: Vec<(&str, String)> = vec![("storage", name.clone()), ("type", pool_type.clone())];
                match pool_type.as_str() {
                    "dir" => fields.push(("path", source.clone())),
                    "nfs" => {
                        let at = source.find(":/").unwrap_or_default();
                        fields.push(("server", source[..at].to_owned()));
                        fields.push(("export", source[at + 1..].to_owned()));
                    }
                    "lvmthin" => {
                        let (vg, thin) = source.split_once('/').unwrap_or_default();
                        fields.push(("vgname", vg.to_owned()));
                        fields.push(("thinpool", thin.to_owned()));
                    }
                    "zfspool" => fields.push(("pool", source.clone())),
                    _ => return Err(Error::new(ErrorKind::Unsupported)),
                }
                let content = if !content.is_empty() {
                    content.join(",")
                } else if pool_type == "nfs" {
                    "backup,iso".to_owned()
                } else {
                    "images,rootdir".to_owned()
                };
                fields.push(("content", content));
                if let Some(node) = node {
                    fields.push(("nodes", node.clone()));
                }
                self.call(Method::Post, "/storage", Some(body(&fields)), true).await?;
            }
            Change::PoolSetActive { active, .. } => {
                let p = pool.expect("resolved");
                let disable = if *active { "0" } else { "1" };
                self.call(Method::Put, &format!("/storage/{}", seg(&p.name)), Some(body(&[("disable", disable.into())])), true).await?;
            }
            Change::PoolDelete { .. } => {
                let p = pool.expect("resolved");
                self.call(Method::Delete, &format!("/storage/{}", seg(&p.name)), None, true).await?;
            }
            // PVE reads a storage's contents on every listing.
            Change::PoolRefresh { .. } => {}
            Change::VolumeCreate { name, gib, format, .. } => {
                let p = pool.expect("resolved");
                let vmid = resource::pve_volume_vmid(name).unwrap_or_default();
                let fields = [
                    ("vmid", vmid.to_string()),
                    ("filename", resource::volume_file_name(p, name, format)),
                    ("size", format!("{gib}G")),
                    ("format", format.clone()),
                ];
                self.call(Method::Post, &format!("{}/content", storage_path(p)?), Some(body(&fields)), true).await?;
            }
            Change::VolumeDelete { volume, .. } => {
                let p = pool.expect("resolved");
                let path = format!("{}/content/{}", storage_path(p)?, seg(volume));
                self.node_task(p.node.as_deref().unwrap_or_default(), Method::Delete, &path, None).await?;
            }
            Change::NetworkCreate { name, node, bridge, cidr, vlan_aware, autostart, .. } => {
                let node = node.as_deref().unwrap_or_default();
                let mut fields: Vec<(&str, String)> = vec![
                    ("iface", name.clone()),
                    ("type", "bridge".into()),
                    ("autostart", if *autostart { "1" } else { "0" }.into()),
                ];
                if let Some(ports) = bridge.as_deref().map(str::trim).filter(|p| !p.is_empty()) {
                    fields.push(("bridge_ports", ports.to_owned()));
                }
                if let Some(cidr) = cidr.as_deref().map(str::trim).filter(|c| !c.is_empty()) {
                    fields.push(("cidr", cidr.to_owned()));
                }
                if *vlan_aware {
                    fields.push(("bridge_vlan_aware", "1".into()));
                }
                self.call(Method::Post, &format!("/nodes/{}/network", seg(node)), Some(body(&fields)), true).await?;
            }
            Change::NetworkEditBridge { ports, cidr, gateway, vlan_aware, autostart, .. } => {
                let n = network.expect("resolved");
                self.edit_bridge(n, ports.as_deref(), cidr.as_deref(), gateway.as_deref(), *vlan_aware, *autostart).await?;
            }
            Change::NetworkDelete { .. } => {
                let n = network.expect("resolved");
                let node = n.node.as_deref().unwrap_or_default();
                self.call(Method::Delete, &format!("/nodes/{}/network/{}", seg(node), seg(&n.name)), None, true).await?;
            }
            Change::NetworkApply { node } => {
                self.check_apply(node, live).await?;
                self.node_task(node, Method::Put, &format!("/nodes/{}/network", seg(node)), None).await?;
            }
            Change::NetworkRevert { node } => {
                self.call(Method::Delete, &format!("/nodes/{}/network", seg(node)), None, true).await?;
            }
            // Refused by `resource::issue` above: libvirt's.
            Change::PoolSetAutostart { .. }
            | Change::VolumeResize { .. }
            | Change::VolumeClone { .. }
            | Change::NetworkEdit { .. }
            | Change::NetworkRestart { .. }
            | Change::NetworkSetActive { .. }
            | Change::NetworkSetAutostart { .. } => return Err(resource::refusal(Issue::Unsupported)),
        }
        Ok(())
    }

    /// PVE's `update_network` sets the interface's `method`/`method6` and
    /// its address families from this request alone (`$param->{method} =
    /// $param->{address} ? 'static' : 'manual'`, pve-manager 9.2.2): an
    /// address not sent is an address dropped. So the ones it has now go
    /// back with it — the IPv4 one unless this edit changes it, and the IPv6
    /// one, which the form does not edit. Read fresh: a listing may be a
    /// while old.
    async fn edit_bridge(
        &self,
        network: &Network,
        ports: Option<&str>,
        cidr: Option<&str>,
        gateway: Option<&str>,
        vlan_aware: Option<bool>,
        autostart: Option<bool>,
    ) -> Result<()> {
        let node = network.node.as_deref().unwrap_or_default();
        let path = format!("/nodes/{}/network/{}", seg(node), seg(&network.name));
        let now = self.call(Method::Get, &path, None, false).await?;
        let current = |key: &str| {
            now.get(key)
                .map(|v| v.as_str().map(str::to_owned).unwrap_or_else(|| v.to_string()))
                .map(|t| t.trim().to_owned())
                .filter(|t| !t.is_empty() && t != "null")
        };
        let address = cidr.map(str::trim);
        let cidr4 = address.map(str::to_owned).or_else(|| current("cidr"));
        let cidr6 = current("cidr6");
        let gw = gateway.map(str::trim);
        // Everything else PVE keeps, and a `0` is not sent: turning something
        // off means naming the key in `delete`.
        let mut delete = Vec::new();
        if address == Some("") {
            delete.push("cidr,gateway");
        }
        // VLAN awareness is a pair of properties: PVE's own editor clears
        // the allowed-VLAN list with it (`bridge_vids` is what writes the
        // `bridge-vids` line, and pvesh drops a bare `0`).
        if vlan_aware == Some(false) {
            delete.push("bridge_vlan_aware,bridge_vids");
        }
        let mut fields: Vec<(&str, String)> = vec![("type", network.mode.clone())];
        if let Some(p) = ports {
            fields.push(("bridge_ports", p.trim().to_owned()));
        }
        if let Some(c) = cidr4.filter(|c| !c.is_empty()) {
            fields.push(("cidr", c));
        }
        if let Some(c) = cidr6 {
            fields.push(("cidr6", c));
        }
        if let Some(g) = gw.filter(|g| !g.is_empty()) {
            fields.push(("gateway", g.to_owned()));
        }
        if vlan_aware == Some(true) {
            fields.push(("bridge_vlan_aware", "1".into()));
        }
        if let Some(on) = autostart {
            fields.push(("autostart", if on { "1" } else { "0" }.into()));
        }
        if !delete.is_empty() {
            fields.push(("delete", delete.join(",")));
        }
        self.call(Method::Put, &path, Some(body(&fields)), true).await?;
        Ok(())
    }

    /// Refuses applying `node`'s pending network configuration when it
    /// touches a management interface — made by a client or anywhere else,
    /// PVE's web UI included — or when the diff does not say whose lines it
    /// changes. Read fresh: an apply is the moment it matters.
    async fn check_apply(&self, node: &str, live: Option<&LiveNet>) -> Result<()> {
        let body = self.call_with(Method::Get, &format!("/nodes/{}/network", seg(node)), None, false, true).await?;
        let Some(diff) = body.get("changes").and_then(Value::as_str).filter(|d| !d.trim().is_empty()) else {
            return Ok(());
        };
        let live = live.filter(|l| l.host == node);
        let touched = net::diff_ifaces(diff, live.map(|l| l.interfaces.as_str()));
        // The listing is the pending configuration: an interface it no longer
        // gives a gateway — or, without the node's own word on what it uses,
        // an address — may be the one the node is managed through until this
        // is applied.
        let mut also = touched.old_gateways.clone();
        if live.is_none() {
            also.extend(touched.old_addressed.iter().cloned());
        }
        let listing = body.get("data").and_then(Value::as_array).cloned().unwrap_or_default();
        let management = management(node, &listing, live, &also);
        let hit: Vec<String> = touched.ifaces.intersection(&management).cloned().collect();
        if !hit.is_empty() {
            return Err(Error::detail(ErrorKind::Unsupported, Detail::ApplyTouchesManagement { ifaces: hit }));
        }
        if touched.unknown {
            return Err(Error::detail(ErrorKind::Unsupported, Detail::ApplyUnreadable));
        }
        Ok(())
    }

    /// `request` on `node`, which answers a UPID or, for a change PVE makes
    /// at once, nothing; the task waited for.
    pub(super) async fn node_task(&self, node: &str, method: Method, path: &str, body: Option<Body>) -> Result<()> {
        let upid = self.call(method, path, body, true).await?;
        if let Some(upid) = upid.as_str().filter(|u| u.starts_with("UPID:")) {
            self.wait_task(node, upid).await?;
        }
        Ok(())
    }

    /// A name taken as [`ErrorKind::Exists`]; a stale digest as
    /// [`ErrorKind::Conflict`]; PVE's permission refusal as
    /// [`ErrorKind::PermissionDenied`] naming the privilege, where, and the
    /// `pveum` line that grants it — the refusal alone says which, not what
    /// to type.
    /// A refusal the caller met on a connection of its own (an upload), in
    /// PVE's words: said as a change's refusal is ([`Client::manage`]).
    pub fn refusal(&self, message: &str, status: Option<u16>) -> Error {
        let mut e = Error::msg(ErrorKind::ActionFailed, message);
        e.status = status;
        self.manage_err(e)
    }

    pub(super) fn manage_err(&self, e: Error) -> Error {
        let message = e.message.clone().unwrap_or_default();
        if message.contains("already exists") || message.contains("already defined") {
            return Error { kind: ErrorKind::Exists, ..e };
        }
        if message.contains("checksum mismatch") || message.contains("file change by other user") {
            return Error { kind: ErrorKind::Conflict, ..e };
        }
        let Some((path, privilege)) = permission_check(&message) else { return e };
        let (token, account) = self.config().account();
        let who = super::acl_who(token, &account);
        let at = super::acl_path_arg(&path);
        let command = match privilege_role(&privilege) {
            Some(role) => format!("pveum acl modify {at} {who} --roles {role}"),
            // No built-in role holds it without far more: a role of its own.
            None => {
                let role = format!("ServerBox-{}", privilege.replace('.', ""));
                format!("pveum role add {role} --privs {privilege}\npveum acl modify {at} {who} --roles {role}")
            }
        };
        let mut out = Error::detail(ErrorKind::PermissionDenied, Detail::NeedsPrivilege { account, privilege, path, command });
        out.message = e.message;
        out.status = e.status;
        out
    }
}

fn body(fields: &[(&str, String)]) -> Body {
    let pairs: Vec<(&str, &str)> = fields.iter().map(|(k, v)| (*k, v.as_str())).collect();
    Body::form(form(&pairs))
}

/// `/nodes/{node}/storage/{storage}`.
fn storage_path(pool: &Pool) -> Result<String> {
    match &pool.node {
        Some(node) => Ok(format!("/nodes/{}/storage/{}", seg(node), seg(&pool.name))),
        None => Err(Error::msg(ErrorKind::InvalidResponse, format!("No node for storage {}", pool.name))),
    }
}

/// The interfaces carrying `node`'s management traffic
/// ([`net::management_ifaces`]), from its listing and — when `live` is that
/// node's — what the node itself says it is using.
fn management(node: &str, listing: &[Value], live: Option<&LiveNet>, also: &BTreeSet<String>) -> BTreeSet<String> {
    let networks = resources::parse_networks(node, listing, &BTreeMap::new(), &BTreeSet::new());
    let gateways6: BTreeSet<String> = listing
        .iter()
        .filter_map(Value::as_object)
        .filter(|e| e.get("gateway6").is_some_and(|g| !g.is_null() && g.as_str() != Some("")))
        .filter_map(|e| resources::str_of(e.get("iface")))
        .collect();
    net::management_ifaces(&networks, live.filter(|l| l.host == node), &gateways6, also)
}

/// `Permission check failed (/storage/local, Datastore.Allocate)` as the
/// path and the privilege.
fn permission_check(message: &str) -> Option<(String, String)> {
    let rest = &message[message.find("Permission check failed (")? + "Permission check failed (".len()..];
    let inner = &rest[..rest.find(')')?];
    let (path, privilege) = inner.split_once(", ")?;
    let path = path.trim();
    let ok = !path.is_empty() && !path.contains(['(', ',']) && !privilege.is_empty();
    (ok && privilege.chars().all(|c| c.is_ascii_alphabetic() || c == '.')).then(|| (path.to_owned(), privilege.to_owned()))
}

/// The narrowest built-in PVE role holding `privilege`; None where only
/// `Administrator` does (`Sys.Modify`).
pub fn privilege_role(privilege: &str) -> Option<&'static str> {
    match privilege {
        "Datastore.AllocateSpace" | "Datastore.Audit" => Some("PVEDatastoreUser"),
        "Datastore.Allocate" | "Datastore.AllocateTemplate" => Some("PVEDatastoreAdmin"),
        "Sys.Audit" => Some("PVEAuditor"),
        "SDN.Use" => Some("PVESDNUser"),
        p if p.starts_with("VM.") => Some("PVEVMAdmin"),
        _ => None,
    }
}
