/**
 * 节点面板 · 节点（协议 / Reality / 证书 / 中转入口）
 *
 * 经典脚本（非 ES module）：由 index.html 按顺序加载，顶层声明在全局词法环境里互相可见。
 * 这样拆分不需要打包器 —— 项目零依赖、零构建的约定不变。
 */
/* ============================== 节点 ============================== */

/* 列表的勾选与排序状态：只服务这一个页面，切页后重置正是想要的行为 */
let NODE_SELECTED = new Set();
let NODE_SORTING = false;
let NODE_ORDER = [];

RENDERERS.nodes = async () => {
  const [d, pd, cd] = await Promise.all([
    api('/api/nodes'),
    api('/api/plans'),
    api('/api/certs'),
  ]);
  state.data.nodes = d.items;
  state.data.serverList = d.servers;
  state.data.planList = pd.items;
  // 节点表单里的「使用已有证书」下拉要用它
  state.data.certList = cd.items.filter((c) => c.hasKey);
  NODE_SELECTED = new Set();

  // 排序草稿：沿用服务端顺序，期间别处新增的节点追加到末尾（不至于因为刷新就丢掉手上的顺序）
  if (NODE_SORTING) {
    const alive = new Set(d.items.map((n) => n.id));
    NODE_ORDER = NODE_ORDER.filter((id) => alive.has(id));
    d.items.forEach((n) => {
      if (!NODE_ORDER.includes(n.id)) NODE_ORDER.push(n.id);
    });
  }

  $('#page-actions').insertAdjacentHTML(
    'beforeend',
    NODE_SORTING
      ? `<button class="btn btn-sm btn-ghost" data-act="node-sort-cancel">取消</button>
         <button class="btn btn-primary btn-sm" data-act="node-sort-submit">提交排序</button>`
      : `<button class="btn btn-sm btn-ghost" data-act="node-sort-start">排序</button>
         <button class="btn btn-sm btn-ghost" data-act="extsubs-open">外部订阅</button>
         <button class="btn btn-primary btn-sm" data-act="node-new">+ 新增节点</button>`,
  );

  const planChip = (pid) => {
    const p = (state.data.planList || []).find((x) => x.id === pid);
    return p
      ? `<span class="chip" style="border-color:${p.color}55;color:${p.color}">${esc(p.name)}</span>`
      : '';
  };

  // 排序模式下按草稿顺序画，其余情况按服务端顺序（服务端已按 sort 排好）
  const items = NODE_SORTING
    ? NODE_ORDER.map((id) => d.items.find((n) => n.id === id)).filter(Boolean)
    : d.items;

  const rows = items.length
    ? items
        .map((n) => {
          // 只有配了地址的入口才进树，空行不会出现在订阅里
          const entries = (n.entries || []).filter((e) => e.host);
          const hasEntries = entries.length > 0;
          const open = state.treeOpen.has(n.id);
          const netLabel = n.protocol === 'hysteria2' ? 'quic' : esc(n.network);

          // 排序模式没有勾选与操作列：首列换成拖动手柄、末列留空，列数与表头保持一致
          const leadCell = NODE_SORTING
            ? `<td><span class="drag-handle" title="按住拖动调整顺序">⠿</span></td>`
            : `<td><input type="checkbox" class="n-pick" data-id="${n.id}" ${
                NODE_SELECTED.has(n.id) ? 'checked' : ''
              }></td>`;

          const parent = `<tr${NODE_SORTING ? ` draggable="true" data-id="${n.id}" class="sort-row"` : ''}>
        ${leadCell}
        <td>
          <div class="tree-cell">
            ${
              hasEntries
                ? `<button class="tree-toggle ${open ? 'open' : ''}" data-act="node-toggle" data-id="${n.id}" title="展开 / 收起中转入口"><i class="caret"></i></button>`
                : `<span class="tree-toggle is-leaf"><i class="caret"></i></span>`
            }
            <div style="min-width:0">
              <div class="cell-name">${esc(n.name)}</div>
              <div class="cell-sub">${esc(n.serverName)}${n.host ? ' · ' + esc(n.host) : ''}${
                hasEntries ? ` · ${entries.length} 个中转入口` : ''
              }</div>
            </div>
          </div>
        </td>
        <td>
          <span class="badge ${PROTO_BADGE[n.protocol] || 'badge-dim'}">${n.protocol}</span>
          ${n.security === 'reality' ? '<span class="badge badge-purple" style="margin-left:4px">reality</span>' : ''}
          ${n.mode === 'standalone' ? '<span class="badge badge-dim" style="margin-left:4px">独立</span>' : ''}
          ${n.mode === 'standalone' && n.kernel === 'singbox' ? '<span class="badge badge-purple" style="margin-left:4px" title="独立节点使用 sing-box 内核">sing-box</span>' : ''}
          ${n.mode === 'imported' ? '<span class="badge badge-purple" style="margin-left:4px">分享</span>' : ''}
        </td>
        <td class="mono">${n.port}</td>
        <td>
          <span class="badge badge-dim">${netLabel}</span>
          ${n.path && n.protocol !== 'hysteria2' ? `<div class="cell-sub mono">${esc(n.path)}</div>` : ''}
        </td>
        <td>
          <div class="chips">
            ${n.plans.length ? n.plans.map((p) => `<span class="chip" style="border-color:${p.color}55;color:${p.color}">${esc(p.name)}</span>`).join('') : '<span class="chip" style="color:var(--warn)">未入套餐</span>'}
          </div>
        </td>
        <td>
          ${
            n.mode === 'imported'
              ? '<span class="badge badge-dim"><i class="dot"></i>分享节点</span>'
              : `<span class="badge ${n.online ? 'badge-ok' : 'badge-dim'}"><i class="dot"></i>${n.online ? '在线' : '离线'}</span>`
          }
          ${n.enabled ? '' : '<span class="badge badge-warn" style="margin-left:4px">停用</span>'}
          ${n.hidden ? '<span class="badge badge-dim" style="margin-left:4px">直连隐藏</span>' : ''}
        </td>
        <td>${syncBadge(n.sync, n.name)}<br>${probeBadge(n.probe)}</td>
        ${
          NODE_SORTING
            ? '<td></td>'
            : `<td>
          <div class="row-actions">
            ${n.mode === 'standalone' ? `<button class="btn btn-sm btn-primary" data-act="node-deploy" data-id="${n.id}">部署</button>` : ''}
            ${n.mode === 'standalone' ? `<button class="btn btn-sm btn-ghost" data-act="node-uninstall" data-id="${n.id}">卸载</button>` : ''}
            <button class="btn btn-sm btn-ghost" data-act="node-probe" data-id="${n.id}" title="从面板发起 TCP/TLS 握手探测，验证安全组与证书">探测</button>
            ${n.enabled
              ? '<button class="btn btn-sm btn-ghost" data-act="node-enabled" data-id="' + n.id + '" title="停用后端口停止监听、订阅同步移除">停用</button>'
              : '<button class="btn btn-sm btn-primary" data-act="node-enabled" data-id="' + n.id + '">启用</button>'}
            ${n.mode !== 'imported' ? '<button class="btn btn-sm btn-ghost" data-act="node-preview" data-id="' + n.id + '">配置</button>' : ''}
            <button class="btn btn-sm btn-ghost" data-act="node-copy" data-id="${n.id}">复制</button>
            <button class="btn btn-sm btn-ghost" data-act="node-edit" data-id="${n.id}">编辑</button>
            <button class="btn btn-sm btn-danger" data-act="node-del" data-id="${n.id}">删</button>
          </div>
        </td>`
        }
      </tr>`;

          const children = entries
            .map((e) => {
              const port = e.port || n.port;
              const plans = (e.planIds || []).length
                ? e.planIds.map(planChip).join('')
                : '<span class="chip" style="color:var(--muted)">继承节点套餐</span>';
              return `<tr class="tree-child ${open ? '' : 'collapsed'}" data-parent="${n.id}">
          <td></td>
          <td>
            <div class="tree-cell tree-child-cell">
              <span class="tree-guide"></span>
              <div style="min-width:0">
                <div class="cell-name">${esc(e.name || '未命名入口')}</div>
                <div class="cell-sub mono">${esc(e.host)}:${port}</div>
              </div>
            </div>
          </td>
          <td><span class="badge badge-purple">中转</span></td>
          <td class="mono">${port}</td>
          <td><span class="badge badge-dim">${netLabel}</span></td>
          <td><div class="chips">${plans}</div></td>
          <td>${
            e.hidden
              ? '<span class="badge badge-warn">订阅隐藏</span>'
              : '<span class="badge badge-ok"><i class="dot"></i>订阅可见</span>'
          }</td>
          <td><span class="badge badge-dim" title="中转入口随节点所在机器一起下发">随节点</span></td>
          <td>
            <div class="row-actions">
              <button class="btn btn-sm btn-ghost" data-act="entry-script" data-id="${n.id}" data-entry="${esc(e.id)}">中转脚本</button>
              <button class="btn btn-sm btn-ghost" data-act="node-edit" data-id="${n.id}">编辑</button>
            </div>
          </td>
        </tr>`;
            })
            .join('');

          // 排序只针对节点本身：中转入口跟着父节点走，排序模式下不展开
          return NODE_SORTING ? parent : parent + children;
        })
        .join('')
    : `<tr><td colspan="9" class="empty"><b>还没有节点</b>节点可以跟随服务器部署，也可以独立部署</td></tr>`;

  $('#view').innerHTML = `
    <div class="card">
      ${
        NODE_SORTING
          ? ''
          : `<div class="bulk-bar hidden" id="n-bulkbar">
        <b style="font-size:12.5px">已选 <span id="n-selcount">0</span> 个</b>
        <button class="btn btn-sm btn-danger" data-act="node-bulk-del">删除</button>
        <button class="btn btn-sm btn-ghost" data-act="node-bulk-clear" style="margin-left:auto">取消选择</button>
      </div>`
      }
      <div class="table-wrap"><table>
        <thead><tr>
          <th style="width:34px">${
            NODE_SORTING ? '' : '<input type="checkbox" id="n-checkall" title="全选">'
          }</th>
          <th>节点</th><th>协议</th><th>端口</th><th>传输</th><th>所属套餐</th><th>状态</th><th>同步</th>
          <th style="text-align:right">${NODE_SORTING ? '' : '操作'}</th>
        </tr></thead>
        <tbody id="n-tbody">${rows}</tbody>
      </table></div>
    </div>
    <p class="hint" style="margin-top:14px">
      ${
        NODE_SORTING
          ? '拖动行调整顺序（中转入口跟着父节点走），提交后列表与订阅都按这个顺序输出；取消则原样丢弃。'
          : '节点若不属于任何套餐，只有「不限套餐」的用户能看到它。独立部署的节点用自己的 token 拉配置，在列表里点「部署」获取命令。'
      }
    </p>`;

  bindNodeList();

  // 存在「待同步」节点（stale=配置已变等 agent 拉 / pending=机器在线但还没回执过）
  // 时启动自动轮询：顶栏按钮变成「自动刷新 Ns」倒数，归零自动重拉。
  // agent 下一轮回执到达后状态翻「已同步」，自动刷新随之停止（见 core.js）
  if (!NODE_SORTING && d.items.some((n) => n.sync && (n.sync.state === 'stale' || n.sync.state === 'pending'))) {
    startAutoRefresh();
  }
};

/* ------------------------- 列表：勾选 / 批量删 / 排序 ------------------------- */

function bindNodeList() {
  const tbody = $('#n-tbody');
  if (!tbody) return;

  if (NODE_SORTING) {
    bindNodeDrag(tbody);
    return;
  }

  tbody.addEventListener('change', (e) => {
    const box = e.target.closest('.n-pick');
    if (!box) return;
    if (box.checked) NODE_SELECTED.add(box.dataset.id);
    else NODE_SELECTED.delete(box.dataset.id);
    paintNodeSelection();
  });

  const all = $('#n-checkall');
  if (all) {
    all.addEventListener('change', (e) => {
      const ids = (state.data.nodes || []).map((n) => n.id);
      if (e.target.checked) ids.forEach((id) => NODE_SELECTED.add(id));
      else ids.forEach((id) => NODE_SELECTED.delete(id));
      $$('#n-tbody .n-pick').forEach((b) => {
        b.checked = e.target.checked;
      });
      paintNodeSelection();
    });
  }
}

/** 勾选状态只更新批量条与全选框，不重画表格 —— 否则刚点的那一下会闪 */
function paintNodeSelection() {
  const bar = $('#n-bulkbar');
  if (bar) bar.classList.toggle('hidden', NODE_SELECTED.size === 0);
  const count = $('#n-selcount');
  if (count) count.textContent = String(NODE_SELECTED.size);

  const all = $('#n-checkall');
  if (all) {
    const total = (state.data.nodes || []).length;
    all.checked = total > 0 && NODE_SELECTED.size === total;
    all.indeterminate = NODE_SELECTED.size > 0 && NODE_SELECTED.size < total;
  }
}

/**
 * 拖拽排序：直接搬 DOM 节点，拖到哪儿看到的就是哪儿，不重画表格。
 * 松手后把 DOM 顺序读回 NODE_ORDER；只有点「提交排序」才写库，取消等于丢弃。
 */
function bindNodeDrag(tbody) {
  let dragId = '';
  const rowOf = (el) => (el ? el.closest('tr[data-id]') : null);
  const readBack = () => {
    const ids = $$('tr[data-id]', tbody).map((tr) => tr.dataset.id);
    if (ids.length) NODE_ORDER = ids;
  };

  tbody.addEventListener('dragstart', (e) => {
    const row = rowOf(e.target);
    if (!row) return;
    dragId = row.dataset.id;
    row.classList.add('dragging');
    if (e.dataTransfer) {
      e.dataTransfer.effectAllowed = 'move';
      try {
        e.dataTransfer.setData('text/plain', dragId);
      } catch {
        /* 某些环境只读，忽略即可 */
      }
    }
  });

  tbody.addEventListener('dragover', (e) => {
    if (!dragId) return;
    e.preventDefault(); // 不拦默认行为就收不到 drop
    const dragged = tbody.querySelector('tr.dragging');
    const over = rowOf(e.target);
    if (!dragged || !over || over === dragged) return;
    // 鼠标在目标行的下半部分 → 插到它后面，上半部分 → 插到它前面
    const rect = over.getBoundingClientRect();
    const after = e.clientY > rect.top + rect.height / 2;
    tbody.insertBefore(dragged, after ? over.nextSibling : over);
  });

  tbody.addEventListener('drop', (e) => {
    if (dragId) e.preventDefault();
    readBack();
  });

  tbody.addEventListener('dragend', () => {
    const row = tbody.querySelector('tr.dragging');
    if (row) row.classList.remove('dragging');
    dragId = '';
    readBack();
  });
}

function nodeSortStart() {
  // 一个节点谈不上排序：直接不进模式，免得提交时后端回一句「排序列表为空」
  const items = state.data.nodes || [];
  if (items.length < 2) return toast('至少要有两个节点才能排序', 'err');
  NODE_SORTING = true;
  NODE_ORDER = items.map((n) => n.id);
  render();
}

function nodeSortCancel() {
  NODE_SORTING = false;
  NODE_ORDER = [];
  render();
}

async function nodeSortSubmit() {
  await api('/api/nodes/order', { method: 'POST', body: JSON.stringify({ ids: NODE_ORDER }) });
  NODE_SORTING = false;
  NODE_ORDER = [];
  toast('顺序已保存，订阅会按这个顺序输出', 'ok');
  render();
}

function nodeBulkDelete() {
  if (!NODE_SELECTED.size) return toast('先勾选节点', 'err');
  const n = NODE_SELECTED.size;
  confirmDialog(
    '批量删除节点',
    `确定删除选中的 ${n} 个节点？服务器上的监听会在下一轮配置下发时撤掉，订阅链接立即失效。`,
    async () => {
      const r = await api('/api/nodes/batch-delete', {
        method: 'POST',
        body: JSON.stringify({ ids: [...NODE_SELECTED] }),
      });
      toast(`已删除 ${r.done} 个节点`, 'ok');
      render();
    },
  );
}

/**
 * 节点启停（列表行按钮）：PUT 只带 enabled，其余字段由后端沿用当前值。
 * 停用 = agent 下一轮配置移除该入站（端口停止监听）+ 订阅立即消失，机器不用动。
 */
async function nodeToggleEnabled(id) {
  const n = (state.data.nodes || []).find((x) => x.id === id);
  if (!n) throw new Error('节点不存在，请刷新后重试');
  await api('/api/nodes/' + id, { method: 'PUT', body: JSON.stringify({ enabled: !n.enabled }) });
  toast(
    n.enabled ? '已停用：agent 下一轮同步时撤掉监听，订阅即时移除' : '已启用：agent 下一轮同步时恢复监听',
    'ok',
  );
  render();
}

/**
 * 复制节点：配置带过来，身份重来 —— 新名字、新端口、新 Reality 密钥。
 * 密钥不复制是有意的：两台机器共用一对密钥，一旦泄露就是双双沦陷。
 */
function nodeCopyFlow(id) {
  const n = (state.data.nodes || []).find((x) => x.id === id);
  if (!n) return;
  const template = {
    ...n,
    id: '',
    copyFrom: n.name,
    name: copyName(n.name, (state.data.nodes || []).map((x) => x.name)),
    token: '',
    reality: n.reality ? { ...n.reality, privateKey: '', publicKey: '', shortId: '' } : {},
    entries: (n.entries || []).map((e) => ({ ...e, id: '' })),
  };
  // 端口交给 pickFreePort 重新分配：复制出来的节点几乎一定要换端口，否则同机必撞
  delete template.port;
  nodeNewFlow(template);
}

/* ------------------------- 端口分配与默认值 ------------------------- */

// 新增节点时给一个随机监听端口：10000-65535，避开本面板里已经用过的端口。
// 后端只按「同一服务器 + 同协议」判重，跨协议 / 跨服务器仍会写出两份相同监听，
// 所以前端把节点与中转入口占用的端口全避开，比撞错之后再改省事。
const PORT_MIN = 10000;
const PORT_MAX = 65535;

function pickFreePort(nodes) {
  const used = new Set();
  for (const n of nodes || []) {
    const p = Number(n.port);
    if (Number.isInteger(p) && p > 0) used.add(p);
    for (const e of n.entries || []) {
      const ep = Number(e.port);
      if (Number.isInteger(ep) && ep > 0) used.add(ep);
    }
  }
  // 随机试 50 次：节点数远小于端口总数，正常一两次就命中
  for (let i = 0; i < 50; i++) {
    const p = PORT_MIN + Math.floor(Math.random() * (PORT_MAX - PORT_MIN + 1));
    if (!used.has(p)) return p;
  }
  // 端口快被占满时退化成顺序扫描，保证仍能给出一个不冲突的值
  for (let p = PORT_MIN; p <= PORT_MAX; p++) if (!used.has(p)) return p;
  return PORT_MIN;
}

// 加密方式的默认值跟着协议走：VLESS 默认 Reality（免证书、抗主动探测），其余默认 TLS；
// ss 自带 AEAD 加密，默认明文直连（上 TLS 是可选增强，不是必需）
function defaultSecurityOf(protocol) {
  if (protocol === 'vless') return 'reality';
  if (protocol === 'ss') return 'none';
  return 'tls';
}

// 新建入口开放的协议：vmess / trojan 仍隐藏（后端兼容存量）。
// 存量节点的协议必须保留在下拉里 —— 选项里没有当前值时 select 显示会错位，
// 一次保存就会把协议悄悄改掉
const CREATABLE_PROTOCOLS = ['vless', 'hysteria2', 'ss'];
function nodeFormProtocols(current) {
  return CREATABLE_PROTOCOLS.includes(current) ? CREATABLE_PROTOCOLS : [...CREATABLE_PROTOCOLS, current];
}

function nodeForm(node, servers) {
  const isNew = !(node && node.id);
  const proto = (node && node.protocol) || 'vless';
  const n = Object.assign(
    {
      mode: 'server',
      protocol: proto,
      network: 'tcp',
      port: isNew ? pickFreePort(state.data.nodes) : 443,
      security: defaultSecurityOf(proto),
      reality: {},
      hy2: {},
    },
    node || {},
  );
  const r = n.reality || {};
  const h = n.hy2 || {};
  // 导入分享节点的部署方式是既成事实：它没有 agent 可切，改成「跟随服务器」会把它
  // 变回一台需要发证、发 UUID 的自建节点，分享来的凭证就此失效。编辑里不给这个开关。
  // 复制/新建时 id 是空的（nodeCopyFlow 会把 id 清掉），所以仍然可选。
  const lockMode = !isNew && n.mode === 'imported';
  const opt = (list, cur) => list.map((x) => `<option value="${x}" ${x === cur ? 'selected' : ''}>${x}</option>`).join('');
  const serverOpts = servers
    .map((s) => `<option value="${s.id}" ${s.id === n.serverId ? 'selected' : ''}>${esc(s.name)} · ${esc(s.host)}</option>`)
    .join('');

  return `
    <div class="section-title">基础</div>
    <div class="field ${lockMode ? 'hidden' : ''}" id="wrap-mode">
      <label>部署方式</label>
      <div class="seg" id="n-mode">
        <button type="button" data-mode="server" class="${n.mode === 'server' ? 'on' : ''}">跟随服务器</button>
        <button type="button" data-mode="standalone" class="${n.mode === 'standalone' ? 'on' : ''}">独立部署</button>
        <button type="button" data-mode="imported" class="${n.mode === 'imported' ? 'on' : ''}">导入分享</button>
      </div>
      <div class="hint" id="n-mode-hint"></div>
    </div>
    ${
      // 锁住时留一句可见的说明：整个「部署方式」区块被藏了，不说一句会让人以为少了什么
      lockMode
        ? `<div class="hint" style="margin:-4px 0 12px">
            部署方式：<b>导入分享</b>。协议 / 端口 / 传输 / 证书等全部来自分享链接，
            编辑里不展示也不改动；要换成别的节点，在下面把链接替换掉即可。
           </div>`
        : ''
    }

    <div id="import-box" class="hidden">
      <div class="field">
        <label>分享链接${lockMode ? '' : '（每行一条）'}</label>
        <textarea id="n-links" rows="7" placeholder="vless://... （也支持 vmess:// / trojan:// / ss:// / hysteria2://）
${lockMode ? '只填一条：保存后会覆盖本节点的地址、端口与凭证' : '每行一条，支持一次粘贴多条批量导入'}">${esc(n.importLink || '')}</textarea>
        <div class="hint" id="n-links-hint"></div>
      </div>
    </div>

    <div class="field hidden" id="wrap-kernel">
      <label>节点内核</label>
      <div class="seg" id="n-kernel">
        <button type="button" data-kernel="xray" class="${n.kernel === 'singbox' ? '' : 'on'}">Xray</button>
        <button type="button" data-kernel="singbox" class="${n.kernel === 'singbox' ? 'on' : ''}">sing-box</button>
      </div>
      <div class="hint">仅独立部署可选（跟随服务器时由服务器内核决定；导入分享没有 agent）。部署脚本按它装 Xray 或固定版 sing-box；sing-box 不支持 VLESS 后量子加密</div>
    </div>

    <div class="form-row">
      <div class="field">
        <label>节点名称</label>
        <input type="text" id="n-name" value="${esc(n.name || '')}" placeholder="如：HK-VLESS-WS">
      </div>
      <div class="field" id="wrap-server">
        <label>所属服务器</label>
        <select id="n-server">${serverOpts || '<option value="">请先添加服务器</option>'}</select>
      </div>
      <div class="field hidden" id="wrap-address">
        <label>地址来源</label>
        <div class="seg" id="n-ipmode">
          <button type="button" data-ipmode="manual" class="${(n.ipMode || 'manual') !== 'auto' ? 'on' : ''}">手动填写</button>
          <button type="button" data-ipmode="auto" class="${n.ipMode === 'auto' ? 'on' : ''}">由服务器上报</button>
        </div>
      </div>
      <div class="field hidden" id="wrap-address-input">
        <label>公网地址</label>
        <input type="text" id="n-address" value="${esc(n.address || '')}" placeholder="1.2.3.4 或 node.example.com">
        <div class="hint" id="n-address-hint"></div>
      </div>
    </div>

    <div class="form-row" id="wrap-proto">
      <div class="field">
        <label>协议</label>
        <select id="n-protocol">${opt(nodeFormProtocols(n.protocol), n.protocol)}</select>
        ${!CREATABLE_PROTOCOLS.includes(n.protocol) ? '<div class="hint">该协议暂不开放新建，仅存量节点编辑保留</div>' : ''}
      </div>
      <div class="field">
        <label>监听端口</label>
        <input type="number" id="n-port" value="${n.port}" min="1" max="65535">
        ${isNew ? '<div class="hint">已随机分配 10000-65535 的空闲端口（避开现有节点），可手动改</div>' : ''}
      </div>
    </div>

    <div id="xray-box">
      <div class="section-title">传输</div>
      <div class="form-row">
        <div class="field">
          <label>传输方式</label>
          <select id="n-network">${opt(['ws', 'tcp', 'grpc', 'httpupgrade'], n.network)}</select>
        </div>
        <div class="field" id="wrap-path">
          <label>路径 / 服务名</label>
          <input type="text" id="n-path" value="${esc(n.path || '')}" placeholder="/ray 或 grpcsvc">
        </div>
      </div>
      <div class="field">
        <label>伪装 Host（可选）</label>
        <input type="text" id="n-host" value="${esc(n.host || '')}" placeholder="cdn.example.com">
      </div>

      <div id="wrap-security">
        <div class="section-title">安全</div>
        <div class="field">
          <label>加密方式</label>
          <select id="n-security">
            <option value="none" ${n.security === 'none' ? 'selected' : ''}>无（明文）</option>
            <option value="tls" ${n.security === 'tls' ? 'selected' : ''}>TLS（需自备证书）</option>
            <option value="reality" ${n.security === 'reality' ? 'selected' : ''}>Reality（无需证书）</option>
          </select>
        </div>
      </div>

      <div id="fp-box" class="hidden">
        <div class="field">
          <label>uTLS 指纹（客户端握手伪装）</label>
          <select id="n-fp">
            <option value="" ${n.fp === '' ? 'selected' : ''}>不模拟</option>
            <option value="chrome" ${(n.fp || 'chrome') === 'chrome' ? 'selected' : ''}>chrome</option>
            <option value="firefox" ${n.fp === 'firefox' ? 'selected' : ''}>firefox</option>
            <option value="safari" ${n.fp === 'safari' ? 'selected' : ''}>safari</option>
            <option value="randomized" ${n.fp === 'randomized' ? 'selected' : ''}>randomized</option>
          </select>
          <div class="hint">只影响客户端 TLS ClientHello 特征，服务端无需配置。Reality 建议 chrome。</div>
        </div>
      </div>

      <label id="ve-box" class="hidden ve-label">
        <input type="checkbox" id="n-ve" ${n.vlessEncryption ? 'checked' : ''} style="width:auto">
        启用 VLESS Encryption（mlkem768x25519plus）
      </label>
      <p class="hint hidden" id="ve-hint">
        需 Xray 25.6.0+ 且服务端与客户端都支持。它替代了 vision 流控解决的 TLS-in-TLS 问题，
        与 Reality 二选一即可；同时开启在部分传输组合下有已知问题。
      </p>

      <div id="ss-box" class="hidden">
        <div class="form-row">
          <div class="field">
            <label>加密协议</label>
            <select id="n-method">${opt(['aes-256-gcm', 'aes-128-gcm', 'chacha20-ietf-poly1305', '2022-blake3-aes-128-gcm', '2022-blake3-aes-256-gcm', '2022-blake3-chacha20-poly1305', 'none'], n.method || 'aes-256-gcm')}</select>
          </div>
          <div class="field">
            <label>密码</label>
            <input type="text" id="n-password" value="${esc(n.password || '')}" placeholder="节点共享密码">
          </div>
        </div>
        <p class="hint hidden" id="ss-method-hint">
          <button type="button" id="n-ss-genkey" class="btn btn-sm btn-ghost">生成密钥</button>
          <span id="ss-method-hint-text"></span>
        </p>
        <p class="hint">Shadowsocks 入站为单用户模式，该节点所有用户共用同一密码，无法按用户计费。</p>
        <p class="hint">选 none 时为不加密明文传输，流量内容可被链路上的任何设备读取，仅建议内网/可信中转场景使用。</p>
      </div>

      <div id="reality-box" class="hidden">
        <div class="form-row">
          <div class="field">
            <label>伪装目标 dest</label>
            <input type="text" id="r-dest" value="${esc(r.dest || 'www.samsung.com:443')}" placeholder="www.samsung.com:443">
          </div>
          <div class="field">
            <label>SNI 列表 serverNames</label>
            <input type="text" id="r-names" value="${esc(r.serverNames || 'www.samsung.com')}" placeholder="www.samsung.com">
          </div>
        </div>
        <div class="hint">
          默认值与服务端 lib/xray.js 的 DEFAULT_REALITY_DEST / SNI 一致。请按节点所在网络换成
          <b>当地可达、流量大、TLS 1.3 且证书与 SNI 匹配</b>的站；避开 microsoft / apple / icloud
          与 .cn / .ru / .ir 结尾的域名 —— Xray 会警告这些目标增加被识别风险。
        </div>
        <div class="field">
          <label>密钥对（服务端私钥 / 客户端公钥）</label>
          <div style="display:flex;gap:8px;align-items:flex-start">
            <div style="flex:1;min-width:0">
              <div class="key-box" id="r-priv">${esc(r.privateKey || '尚未生成')}</div>
              <div class="hint">私钥只下发给服务器，不会出现在订阅里</div>
            </div>
            <button class="btn btn-sm" id="gen-keys" type="button" style="flex-shrink:0">生成</button>
          </div>
          <div class="key-box" id="r-pub" style="margin-top:8px">${esc(r.publicKey || '公钥将用于客户端 pbk 参数')}</div>
        </div>
        <div class="form-row">
          <div class="field">
            <label>shortId</label>
            <input type="text" id="r-sid" value="${esc(r.shortId || '')}" placeholder="8 位十六进制">
          </div>
          <div class="field">
            <label>流控 flow</label>
            <select id="r-flow">
              <option value="xtls-rprx-vision" ${r.flow !== '' ? 'selected' : ''}>xtls-rprx-vision（推荐）</option>
              <option value="" ${r.flow === '' ? 'selected' : ''}>关闭流控</option>
            </select>
          </div>
        </div>
        <label class="ve-label" style="margin-top:10px">
          <input type="checkbox" id="r-strict" ${r.strictMode ? 'checked' : ''} style="width:auto">
          严格模式：只接受 Xray 内核客户端（v2rayN / v2rayNG）
        </label>
        <div class="hint">
          默认关闭，服务端下发 <code>minClientVer=0.0.0</code>，Clash / mihomo / sing-box 都能连。
          勾选后回到 Xray 官方最低版本 <code>v26.3.27</code>：mihomo 与 sing-box 在 REALITY
          握手中固定声明自己是 <code>1.8.2</code>，会被判成「客户端过旧」直接拒掉，客户端只看得到
          timeout 或 <code>reality verification failed</code>，服务端日志也不说原因。
          <b>只在确认所有用户都用 Xray 内核时才开启</b>，抗主动探测的收益小于用户连不上的代价。
        </div>
      </div>
    </div>

    <!-- 证书：TLS 与 Hysteria2 共用一套 -->
    <div id="cert-box" class="hidden">
      <div class="section-title">TLS 证书</div>
      <div class="field">
        <label>SNI / 域名</label>
        <input type="text" id="n-sni" value="${esc(n.sni || '')}" placeholder="hk1.example.com">
      </div>
      <div class="field">
        <label>证书来源</label>
        <select id="n-certmode">
          <option value="self" ${(n.certMode || 'path') === 'self' ? 'selected' : ''}>自动生成自签证书</option>
          <option value="ref" ${n.certMode === 'ref' ? 'selected' : ''}>使用「证书」页里的证书（推荐）</option>
          <option value="path" ${(n.certMode || 'path') === 'path' ? 'selected' : ''}>服务器上的证书路径</option>
          ${
            // 「粘贴证书」和「节点机 ACME」已经收进「证书」页统一管理，新建时不再提供。
            // 但存量节点如果正用着，这个选项必须留着 —— 否则编辑一次别的字段，
            // 下拉会落到第一项，保存时静默把 certMode 改成了 self。
            n.certMode === 'content'
              ? '<option value="content" selected>（旧）粘贴证书内容</option>'
              : ''
          }
          ${n.certMode === 'acme' ? '<option value="acme" selected>（旧）节点机 ACME</option>' : ''}
        </select>
        ${
          n.certMode === 'content' || n.certMode === 'acme'
            ? `<div class="hint" style="color:var(--warn)">
                这个模式已不再新增：证书统一到「证书」页管理（可以粘贴，也可以自动申请）。
                这里只是保留原配置，改成「使用『证书』页里的证书」才能享受自动续期与多机共用。
               </div>`
            : ''
        }
      </div>

      <div id="cert-ref-box" class="hidden">
        <div class="field">
          <label>选择证书</label>
          <select id="n-certref">
            ${(() => {
              const list = state.data.certList || [];
              if (!list.length) return '<option value="">（还没有已签发的证书）</option>';
              return list
                .map(
                  (c) =>
                    `<option value="${esc(c.id)}" ${n.certId === c.id ? 'selected' : ''}>${esc(
                      c.domains.join(', '),
                    )}${c.wildcard ? ' · 通配符' : ''}${c.daysLeft !== null ? ` · 剩 ${c.daysLeft} 天` : ''}</option>`,
                )
                .join('');
            })()}
          </select>
          <div class="hint">
            由面板统一签发并分发给本机，节点机上不用装 acme.sh。
            没有合适的就到「证书」页新建一张 —— 通配符证书可以被多个节点共用。
          </div>
        </div>
      </div>

      <div id="cert-path-box">
        <div class="form-row">
          <div class="field">
            <label>证书路径</label>
            <input type="text" id="n-cert" value="${esc(n.certFile || '')}" placeholder="/etc/ssl/x/fullchain.pem">
          </div>
          <div class="field">
            <label>私钥路径</label>
            <input type="text" id="n-key" value="${esc(n.keyFile || '')}" placeholder="/etc/ssl/x/privkey.pem">
          </div>
        </div>
      </div>

      <div id="cert-content-box" class="hidden">
        <div class="field">
          <label>证书 PEM（含证书链）</label>
          <textarea id="n-certpem" placeholder="-----BEGIN CERTIFICATE-----">${esc(n.certPem || '')}</textarea>
        </div>
        <div class="field">
          <label>私钥 PEM</label>
          <textarea id="n-keypem" placeholder="-----BEGIN PRIVATE KEY-----">${esc(n.keyPem || '')}</textarea>
        </div>
        <p class="hint">agent 会把它写入 /etc/nodepanel/certs/&lt;节点ID&gt;/ 并在配置中引用，权限 0600。</p>
      </div>

      <div id="cert-domain-box" class="hidden">
        <div class="field">
          <label>证书域名 / CN</label>
          <input type="text" id="n-selfcn" value="${esc(n.selfCN || '')}" placeholder="留空则取上面的 SNI">
        </div>
        <div class="alert alert-warn" id="acme-warn" style="display:none">
          <b>这是旧路径，建议改用「使用『证书』页里的证书」：</b>
          <br>面板机签发后自动分发到本机，节点机不用装 acme.sh，也不需要 80 端口。
          <br><br><b>继续用节点机 ACME 的话，以下缺一不可：</b>
          <br>1. 该域名已解析到本节点服务器的 IP（A 记录，Let's Encrypt 会来验证）；
          <br>2. 节点服务器 80 端口可对外访问且未被占用（申请时 agent 要临时监听它）；
          <br>3. 节点服务器能访问外网（get.acme.sh 与 Let's Encrypt API）。
          <br>不满足时证书永远签不下来，节点会持续回执「证书未就绪」而起不来；确认不了的先改用「自动生成自签证书」。域名与 80 端口就位后，agent 会自动完成安装 acme.sh、签发、续期（acme.sh 定时任务）。
        </div>
        <p class="hint" id="cert-domain-hint"></p>
      </div>
    </div>

    <div id="hy2-box" class="hidden">
      <div class="section-title">Hysteria2</div>
      <p class="hint" style="margin:0 0 12px">Hysteria2 必须启用 TLS，证书与 SNI 在上方「TLS 证书」中统一配置。</p>
      <div class="field">
        <label>承载方式</label>
        <div class="seg" id="h-via">
          <button type="button" data-via="hysteria" class="${(n.hy2Via || 'hysteria') !== 'singbox' ? 'on' : ''}">独立 hysteria 实例</button>
          <button type="button" data-via="singbox" class="${n.hy2Via === 'singbox' ? 'on' : ''}">sing-box 入站</button>
        </div>
        <div class="hint" id="h-via-hint">
          默认用独立 hysteria 实例（功能全）。选 <b>sing-box 入站</b>的前提是机器内核是
          sing-box，且以下两项不可用：<b>伪装站点</b>与<b>出站强制 IPv4</b>（sing-box 无对应能力）；
          流量计量改走 v2ray_api。宿主是 Xray 内核的机器此选项无效（保存后按独立实例部署）。
        </div>
      </div>
      <div class="form-row">
        <div class="field">
          <label>混淆 obfs</label>
          <select id="h-obfs">
            <option value="" ${h.obfs !== 'salamander' ? 'selected' : ''}>关闭</option>
            <option value="salamander" ${h.obfs === 'salamander' ? 'selected' : ''}>salamander</option>
          </select>
        </div>
        <div class="field">
          <label>混淆密码</label>
          <div class="gen-group">
            <input type="text" id="h-obfs-pass" value="${esc(h.obfsPassword || '')}" placeholder="混淆开启时必填">
            <button class="btn btn-sm" id="gen-obfs" type="button" style="flex-shrink:0">生成</button>
          </div>
        </div>
      </div>
      <div class="form-row">
        <div class="field">
          <label>上行带宽（Mbps）</label>
          <input type="number" id="h-up" value="${h.upMbps || 100}" min="1">
        </div>
        <div class="field">
          <label>下行带宽（Mbps）</label>
          <input type="number" id="h-down" value="${h.downMbps || 200}" min="1">
        </div>
      </div>
      <div class="hint" style="margin:-6px 0 12px">
        填这条线路的<b>实测吞吐</b>（建议 70–80%），下行要大于上行。
        服务端与订阅都会下发这两个值，Clash / mihomo 拿到就按它走 Brutal ——
        填得比真实链路高，丢包会被「补偿性多发」放大，表现为忽快忽慢甚至断流。
      </div>
      <div class="field">
        <label>伪装站点（可选）</label>
        <input type="text" id="h-mask" value="${esc(h.maskUrl || '')}" placeholder="https://news.ycombinator.com/">
        <div class="hint">未通过认证的访问会跳转到这个网站。必须带 http(s):// 前缀，留空则伪装为 404</div>
      </div>

      <div class="section-title" style="margin-top:18px">端口跳跃（可选）</div>
      <div class="form-row">
        <div class="field">
          <label>跳跃端口范围</label>
          <input type="text" id="h-hop" value="${esc(h.hop || '')}" placeholder="40000-40499">
        </div>
        <div class="field">
          <label>跳变间隔（秒）</label>
          <input type="number" id="h-hop-int" value="${h.hopInterval || 30}" min="5" max="600">
        </div>
      </div>
      <div class="hint" style="margin:-6px 0 12px">
        客户端在范围内每 N 秒换一个目标端口，绕开「单端口 UDP 被限速」。服务端仍然只监听上面那个端口，
        范围内的其余端口由 agent 装 NAT 转发规则送进来（<code>ss</code> 里只会看到一个端口，这是正常的）。
        <br>· 留空 = 关闭；<b>至少 2 个端口</b>（只填一个等于没跳），建议 100–1000 个连续端口（上限 1000），
        别写 20000-50000 那种三万端口。
        <br>· <b>云安全组必须放行整段 UDP</b>：少放一个，客户端跳到那儿就断一个 hop 周期。
        <br>· 服务端要有 <b>nft 或 iptables</b> 才能把范围内的端口转进来：agent 缺了会自己装
        （Alpine 上是 <code>apk add nftables</code>），装不上时这台机器仍可按单端口使用，
        面板会报「端口跳跃未生效」。
        <br>· 范围不能包含本节点或同机其它节点的端口，也不能落在 29000-29899（流量统计端口）。
        <br>· <b>与「中转入口」互斥</b>：客户端连的是入口机，落地机的转发表看不到这批流量 ——
        保留任一入口时不能填范围（填了就保存不了）。
      </div>
    </div>

    <div id="egress-box">
      <div class="section-title">出站</div>
      <label class="ve-label">
        <input type="checkbox" id="n-force-v4" ${n.forceV4 ? 'checked' : ''} style="width:auto">
        强制 IPv4 出站
      </label>
      <div class="hint">
        只影响<b>服务端主动连目标网站</b>时用哪个协议栈，入站照旧双栈 —— 客户端仍然可以用 IPv6 连进来。
        适用于「v6 能连、但机器 v6 出口不通」的情况：那种机器上访问任何网站都超时，
        日志里是一串 <code>dial tcp6 … i/o timeout</code>。<br>
        另一种可选项是「优先 v4、v6 兜底」，本面板暂时只做严格 v4：先保证能用，
        真需要双栈回退再说。
      </div>
    </div>

    <div class="section-title">归属套餐</div>
    <div class="field">
      <label>套餐（可多选）</label>
      <div class="ms" id="n-plans">
        <button type="button" class="ms-toggle">
          <span class="ms-text">未选择套餐</span><span class="caret">▼</span>
        </button>
      </div>
      <div class="hint">决定哪些套餐的用户能看到这个节点；不选则只有「不限套餐」的用户可用。</div>
    </div>

    <div class="section-title">中转入口</div>
    <div id="entries-box">
      <div class="alert alert-warn hidden" id="entries-hop-warn" style="margin:0 0 10px;font-size:12px;line-height:1.6"></div>
      <div id="entries-list"></div>
      <button class="btn btn-sm" id="entry-add" type="button" style="margin-top:9px">+ 添加入口</button>
      <p class="hint" style="margin-top:9px" id="entries-hint">
        客户端连接入口地址，流量经 L4 转发落到本节点所在机器，<b>一个入口发布为订阅里的一条节点</b>，
        方便客户端自动选路与故障转移。不填任何入口 = 直连。入口机器上执行「节点 → 部署 → 中转脚本」即可。
        <br>· 与「端口跳跃」<b>互斥</b>：填了跳跃范围就不能再用中转入口（客户端连的是入口机，落地机的转发表看不到这批流量）。
        <br>· 多个入口时，拖动每行左侧的 <b>⋮⋮</b> 调整顺序，订阅里的入口顺序与之相同。
      </p>
      <p class="hint hidden" id="entries-plan-notice" style="margin-top:6px;color:var(--warn);line-height:1.6">
        入口套餐只决定订阅里显示哪几条链接，<b>拦不住人</b>：能直连本节点的用户都能通过这个入口访问。
        要让中转成为高等级专属，请另建一个高等级节点（同机换端口即可），把入口挂在那个节点上。
      </p>
    </div>

    <div style="display:flex;gap:18px;flex-wrap:wrap;margin-top:6px">
      <label class="ve-label" style="margin:0">
        <input type="checkbox" id="n-enabled" ${n.enabled === false ? '' : 'checked'} style="width:auto">
        <span>启用该节点</span>
      </label>
      <label class="ve-label" style="margin:0">
        <input type="checkbox" id="n-hidden" ${n.hidden ? 'checked' : ''} style="width:auto">
        <span>在订阅中隐藏直连（不影响中转入口）</span>
      </label>
    </div>
    <p class="hint" style="margin-top:7px">
      「启用」决定服务是否监听，关闭后节点彻底不可用；「隐藏」只影响订阅里的直连条目，
      已配置的中转入口依然可用——这样你可以只卖中转、不暴露落地 IP。
    </p>`;
}

function bindNodeForm(mask) {
  const modeHint = () => {
    const mode = $('#n-mode button.on', mask).dataset.mode;
    $('#n-mode-hint', mask).textContent =
      mode === 'server'
        ? '跟随服务器：使用服务器 token，随服务器 agent 一起下发'
        : mode === 'standalone'
          ? '独立部署：生成独立 token 与部署命令，适合单机单节点'
          : '导入分享：粘贴他人提供的分享链接（合租节点 / 机场单节点）。不部署 agent、不动别人的服务器，仅进订阅；凭证来自链接，可照常配置中转入口';
  };

  /**
   * 端口跳跃与中转入口互斥（服务端 hopError 也会拦，这里提前给出可视反馈）：
   *   - 填了范围：不允许再加新入口（加了也保存不了）
   *   - 已经有入口：红字说清怎么解，入口行仍可编辑，方便就地删掉
   * 单向就够了 —— 跳跃范围的输入框只在 Hysteria2 表单里，非 hy2 节点不受影响。
   */
  function syncHopGate() {
    const box = $('#entries-box', mask);
    const addBtn = $('#entry-add', mask);
    if (!box || !addBtn) return;
    const isHy2 = $('#n-protocol', mask).value === 'hysteria2';
    const hop = $('#h-hop', mask);
    const locked = isHy2 && !!hop && hop.value.trim() !== '';
    const rows = $$('.entry-row', box).length;

    addBtn.disabled = locked;
    addBtn.title = locked ? '已填写端口跳跃范围，不能再添加中转入口' : '';

    const warn = $('#entries-hop-warn', mask);
    if (!warn) return;
    const conflict = locked && rows > 0;
    warn.classList.toggle('hidden', !conflict);
    if (conflict) {
      warn.innerHTML =
        `已填写端口跳跃范围，与中转入口互斥：下面这 ${rows} 个入口不会生效（订阅里也不会带跳跃范围）。` +
        '请删除这些入口，或把上方的范围清空。';
    }
  }

  const sync = () => {
    const mode = $('#n-mode button.on', mask).dataset.mode;
    const proto = $('#n-protocol', mask).value;
    const security = $('#n-security', mask).value;
    const net = $('#n-network', mask).value;
    const isHy2 = proto === 'hysteria2';
    const isImported = mode === 'imported';

    $('#wrap-server', mask).classList.toggle('hidden', mode !== 'server');
    $('#wrap-address', mask).classList.toggle('hidden', mode !== 'standalone');
    // 节点内核：只有独立部署才可选（0.2.1 起 sing-box 也承载 Hysteria2，hy2 同样有内核语义）
    $('#wrap-kernel', mask).classList.toggle('hidden', mode !== 'standalone');

    // hy2 承载方式（0.2.3）：生效内核是 sing-box 才可选 sing-box 入站 —— Xray 内核的
    // 机器没有 sing-box 进程，选项禁用并强制回独立实例（一台机器只跑一个节点内核）
    if (isHy2) {
      const kSeg = $('#n-kernel button.on', mask);
      const hostS = mode === 'server'
        ? (state.data.servers || []).find((x) => x.id === ($('#n-server', mask) || {}).value)
        : null;
      // 生效内核：standalone 看节点内核选择（编辑模式表单已按节点内核初始化 seg）；
      // server 型看宿主 servers.kernel —— 宿主未选时按 Xray 锁定
      const effKernel = mode === 'standalone'
        ? (kSeg && kSeg.dataset.kernel) || 'xray'
        : (hostS && hostS.kernel === 'singbox' ? 'singbox' : 'xray');
      const sbBtn = $('#h-via button[data-via="singbox"]', mask);
      if (sbBtn) {
        sbBtn.disabled = effKernel !== 'singbox';
        if (effKernel !== 'singbox' && sbBtn.classList.contains('on')) {
          const hyBtn = $('#h-via button[data-via="hysteria"]', mask);
          if (hyBtn) hyBtn.classList.add('on');
          sbBtn.classList.remove('on');
        }
      }
      const viaHint = $('#h-via-hint', mask);
      if (viaHint) {
        viaHint.innerHTML = effKernel === 'singbox'
          ? '默认用独立 hysteria 实例（功能全）。选 <b>sing-box 入站</b>则由 sing-box 承载：伪装站点与出站强制 IPv4 不可用（相关输入已禁用，伪装站点保存时清空）；流量计量改走 v2ray_api。'
          : '宿主/节点内核是 <b>Xray</b>：Hysteria2 由<b>独立 hysteria 实例</b>承载（一台机器只跑一个节点内核，不引入 sing-box 进程）。切到 sing-box 内核后可选由 sing-box 入站承载。';
      }
      const sbVia = effKernel === 'singbox' && sbBtn && sbBtn.classList.contains('on');
      const maskEl = $('#h-mask', mask);
      if (maskEl) maskEl.disabled = !!sbVia;
      const fv = $('#n-force-v4', mask);
      if (fv) fv.disabled = !!sbVia;
    }

    const nodeAuto = $('#n-ipmode button.on', mask).dataset.ipmode === 'auto';
    $('#wrap-address-input', mask).classList.toggle('hidden', mode !== 'standalone' || nodeAuto);
    $('#n-address-hint', mask).textContent = nodeAuto
      ? '部署后由 agent 自动上报公网 IP，这里可留空'
      : '客户端实际连接的地址，必须是客户端能访问到的 IP 或域名';

    // 导入分享：自建节点的整套配置（协议 / 端口 / 传输 / 安全 / 证书 / 出站）不适用，
    // 字段全部来自链接解析，表单只留链接、名称、套餐、中转入口与启停 / 显隐
    $('#import-box', mask).classList.toggle('hidden', !isImported);
    $('#n-links-hint', mask).textContent = !isImported
      ? ''
      : $('#wrap-mode', mask).classList.contains('hidden')
        ? '链接留原样就只改名字，协议 / 端口 / 证书一概不动；换成另一条链接会覆盖本节点的地址、端口与凭证'
        : '节点名称留空时使用链接里的名字；凭证与 Reality / TLS 参数都从链接解析。导入后想换节点，在编辑里重新粘贴链接即可';
    $('#wrap-proto', mask).classList.toggle('hidden', isImported);
    $('#xray-box', mask).classList.toggle('hidden', isImported || isHy2);
    $('#hy2-box', mask).classList.toggle('hidden', isImported || !isHy2);
    $('#egress-box', mask).classList.toggle('hidden', isImported);


    $('#ss-box', mask).classList.toggle('hidden', isImported || proto !== 'ss');
    $('#reality-box', mask).classList.toggle('hidden', security !== 'reality' || isHy2);
    $('#wrap-path', mask).classList.toggle('hidden', net === 'tcp');

    // ss 的传输面锁定 tcp：订阅面的 ss://（SIP002）链接不带传输参数，若放开
    // ws/grpc 会出现「服务端 ws、客户端 tcp」的下发/订阅不一致。Reality 同样
    // 不对 ss 开放（主流内核没有成熟的 SS+REALITY 生态；ss 自带 AEAD 也无需伪装）
    const netSel = $('#n-network', mask);
    if (proto === 'ss') {
      netSel.value = 'tcp';
      netSel.disabled = true;
    } else {
      netSel.disabled = false;
    }
    // ss 没有「传输层加密」这个维度（协议自带 AEAD，none = 明文）：整个安全区隐藏、
    // security 锁 none，保存 payload 一律写 none —— 想上 TLS 的场景直接用别的协议
    const secWrap = $('#wrap-security', mask);
    if (secWrap) {
      secWrap.classList.toggle('hidden', proto === 'ss');
      if (proto === 'ss') $('#n-security', mask).value = 'none';
    }

    // uTLS 指纹：有 TLS/Reality 时才相关
    const fpOn = !isHy2 && security !== 'none';
    $('#fp-box', mask).classList.toggle('hidden', !fpOn);

    // VLESS Encryption：仅 VLESS 可选；sing-box 内核不支持（服务端编译不出可用配置），
    // 禁用输入并说明 —— 保存时服务端 kernelError 也会拦，这里提前给出可视反馈
    const kernelBtn = $('#n-kernel button.on', mask);
    const sbKernel = !!(kernelBtn && kernelBtn.dataset.kernel === 'singbox');
    const veOn = proto === 'vless' && !isHy2;
    $('#ve-box', mask).classList.toggle('hidden', !veOn);
    $('#ve-hint', mask).classList.toggle('hidden', !veOn);
    const veEl = $('#n-ve', mask);
    if (veEl) {
      veEl.disabled = sbKernel;
      if (sbKernel && veEl.checked) veEl.checked = false;
      $('#ve-hint', mask).textContent = sbKernel
        ? 'sing-box 内核不支持 VLESS Encryption（mlkem768）：选项已禁用。要使用后量子加密请把节点放回 Xray 内核的服务器，或改用独立部署选 Xray'
        : '需 Xray 25.6.0+ 且服务端与客户端都支持。它替代了 vision 流控解决的 TLS-in-TLS 问题，与 Reality 二选一即可；同时开启在部分传输组合下有已知问题。';
    }

    // 证书：TLS 或 Hysteria2 都需要。导入分享节点除外 —— 证书来自链接（含自签指纹 /
    // allowInsecure），面板既不下发也不签发，展示出来只会让人以为在这儿能改
    const needCert = !isImported && (isHy2 || security === 'tls');
    $('#cert-box', mask).classList.toggle('hidden', !needCert);

    // Hysteria2 没有「不加密」这个选项，而 path 模式留空等于没证书（服务直接起不来）。
    // 所以切到 hy2 时，只要用户还没手动选过证书来源、也没填过路径，就默认走自签 ——
    // agent 会现场用 openssl 生成，订阅里自动带 insecure。
    const cmSel = $('#n-certmode', mask);
    if (isHy2 && !certModeTouched && cmSel.value === 'path' && !$('#n-cert', mask).value.trim()) {
      cmSel.value = 'self';
    }
    const cm = cmSel.value;
    $('#cert-path-box', mask).classList.toggle('hidden', cm !== 'path');
    $('#cert-content-box', mask).classList.toggle('hidden', cm !== 'content');
    $('#cert-ref-box', mask).classList.toggle('hidden', cm !== 'ref');
    const needDomain = cm === 'self' || cm === 'acme';
    $('#cert-domain-box', mask).classList.toggle('hidden', !needDomain);
    // ACME 前提是硬条件：不满足 = 证书签不下来 = 节点起不来，用警示块显式列出
    $('#acme-warn', mask).style.display = cm === 'acme' ? '' : 'none';
    $('#cert-domain-hint', mask).textContent =
      cm === 'acme'
        ? 'agent 自动安装 acme.sh 并向 Let\'s Encrypt 申请证书，之后由 acme.sh 定时任务自动续期（失败重试有 30 分钟冷静期，防触发 CA 限速）。'
        : 'agent 用 openssl 生成 10 年自签证书，并把证书 SHA-256 指纹随回执报回面板：订阅链接自动带证书锁定参数（Xray 系为 pcs，Hysteria2 为 pinSHA256，均映射 pinnedPeerCertSha256），新版 Xray-core（v26.2.6 起，已移除 allowInsecure）与新版 v2rayN 可直接导入使用；指纹上报前的过渡期回退 allowInsecure=1（兼容 24.x 及更早核心），Clash 订阅始终用 skip-cert-verify。生产环境建议改用 ACME 证书。';

    syncHopGate();
    modeHint();
  };

  $('#n-mode', mask).addEventListener('click', (e) => {
    const btn = e.target.closest('button[data-mode]');
    if (!btn) return;
    $$('#n-mode button', mask).forEach((b) => b.classList.toggle('on', b === btn));
    sync();
  });
  // 加密方式的默认值跟着协议走，但只在用户没手动改过时跟随：
  // 手动选了 TLS 之后，再切协议不该被强行改回去
  let securityTouched = false;
  let certModeTouched = false;
  $('#n-security', mask).addEventListener('change', () => {
    securityTouched = true;
  });
  $('#n-protocol', mask).addEventListener('change', () => {
    if (!securityTouched) $('#n-security', mask).value = defaultSecurityOf($('#n-protocol', mask).value);
    sync();
  });
  ['#n-security', '#n-network'].forEach((sel) => {
    $(sel, mask).addEventListener('change', sync);
  });
  $('#n-certmode', mask).addEventListener('change', () => {
    certModeTouched = true;
    sync();
  });

  // ss 2022 系加密的密码是「密钥字节的 base64」：aes-128 → 16 字节 → 22 字符；
  // aes-256 与 chacha20-poly1305（256 位密钥）→ 32 字节 → 44 字符。内核严格校验，
  // 格式不对整份配置加载失败（v2rayN 直接报 bad key 起不来）。选中 2022 系时给出
  // 格式提示 + 一键生成合法密钥，避免把 hex 串之类的「看起来很随机」的密码存进去
  const SS2022_BYTES = {
    '2022-blake3-aes-128-gcm': 16,
    '2022-blake3-chacha20-poly1305': 32,
    '2022-blake3-aes-256-gcm': 32,
  };
  const ssMethodHint = () => {
    const need = SS2022_BYTES[$('#n-method', mask).value] || 0;
    $('#ss-method-hint', mask).classList.toggle('hidden', !need);
    if (need) {
      $('#ss-method-hint-text', mask).textContent =
        ` 2022 系加密的密码必须是 ${need} 字节密钥的 base64 编码（${need === 16 ? 22 : 44} 个字符），` +
        '内核会严格校验，格式不对会让整份配置加载失败 —— 点「生成密钥」自动生成';
    }
  };
  $('#n-method', mask).addEventListener('change', ssMethodHint);
  $('#n-ss-genkey', mask).addEventListener('click', () => {
    const need = SS2022_BYTES[$('#n-method', mask).value] || 16;
    const raw = crypto.getRandomValues(new Uint8Array(need));
    $('#n-password', mask).value = btoa(String.fromCharCode(...raw));
  });
  ssMethodHint();

  // 跳跃范围与中转入口互斥：边输边提示，不用等点保存才报错
  const hopInput = $('#h-hop', mask);
  if (hopInput) hopInput.addEventListener('input', syncHopGate);

  // hy2 承载方式切换（0.2.3）：sing-box 入站不支持伪装站点与 forceV4 ——
  // 选中时禁用这两项输入（payload 侧 maskUrl 直接清空），切回独立实例时恢复
  const applyHyVia = () => {
    const on = $('#h-via button.on', mask);
    const sbVia = !!(on && on.dataset.via === 'singbox');
    const maskEl = $('#h-mask', mask);
    if (maskEl) maskEl.disabled = sbVia;
    const fv = $('#n-force-v4', mask);
    if (fv) fv.disabled = sbVia;
    const hint = $('#h-via-hint', mask);
    if (hint) {
      hint.innerHTML = sbVia
        ? '已选 <b>sing-box 入站</b>承载：伪装站点与出站强制 IPv4 不可用（相关输入已禁用，伪装站点保存时清空），流量计量走 v2ray_api。前提是机器内核是 sing-box —— Xray 内核的机器保存后会回落到独立实例。'
        : '默认用独立 hysteria 实例（功能全）。选 <b>sing-box 入站</b>的前提是机器内核是 sing-box，且伪装站点与出站强制 IPv4 不可用；流量计量改走 v2ray_api。宿主是 Xray 内核的机器此选项无效（保存后按独立实例部署）。';
    }
  };
  applyHyVia();
  $('#h-via', mask).addEventListener('click', (e) => {
    const btn = e.target.closest('button[data-via]');
    if (!btn) return;
    $$('#h-via button', mask).forEach((b) => b.classList.toggle('on', b === btn));
    applyHyVia();
  });

  $('#n-ipmode', mask).addEventListener('click', (e) => {
    const btn = e.target.closest('button[data-ipmode]');
    if (!btn) return;
    $$('#n-ipmode button', mask).forEach((b) => b.classList.toggle('on', b === btn));
    sync();
  });

  // 节点内核切换（独立部署）：联动 VLESS Encryption 的禁用状态（sing-box 不支持）
  $('#n-kernel', mask).addEventListener('click', (e) => {
    const btn = e.target.closest('button[data-kernel]');
    if (!btn) return;
    $$('#n-kernel button', mask).forEach((b) => b.classList.toggle('on', b === btn));
    sync();
  });

  // 宿主切换（server 型）：宿主内核决定 hy2 承载方式的可选性（xray 内核锁定独立实例）
  $('#n-server', mask).addEventListener('change', sync);

  // 生成一对 Reality 密钥并填进表单（按钮与「新增节点」预热共用）
  const fillRealityKeys = async () => {
    const k = await api('/api/reality/keys', { method: 'POST' });
    $('#r-priv', mask).textContent = k.privateKey;
    $('#r-pub', mask).textContent = k.publicKey;
    $('#r-sid', mask).value = k.shortId;
    return k;
  };

  const genKeysBtn = $('#gen-keys', mask);
  genKeysBtn.addEventListener('click', () => {
    withLoading(
      genKeysBtn,
      async () => {
        try {
          await fillRealityKeys();
          toast('已生成 Reality 密钥对', 'ok');
        } catch (err) {
          showError(err);
        }
      },
      '生成中',
    );
  });

  // 新增（含复制）默认就是 VLESS + Reality：进门先把密钥对备好，
  // 免得用户填完名称和端口、点「创建」才发现私钥是空的。
  // 复制过来的节点密钥是清空的，所以这里按「有没有密钥」判断，而不是按「是不是新增」
  const hasKeys = () => /^[\w-]{43}$/.test($('#r-priv', mask).textContent.trim());
  if ($('#n-security', mask).value === 'reality' && !hasKeys()) {
    fillRealityKeys().catch(() => {
      /* 失败就留空，提交前 ensureRealityKeys 还会再补一次 */
    });
  }

  /* 套餐多选下拉框 */
  // 放在 state 上：readNodeForm 是独立函数，闭包变量在那里访问不到
  state.planDraft = new Set(
    (Array.isArray(state.editingNode && state.editingNode.planIds) ? state.editingNode.planIds : []),
  );
  const selectedPlans = state.planDraft;
  const allPlans = state.data.planList || [];
  const msToggle = $('.ms-toggle', mask);
  const msText = $('.ms-text', mask);

  const renderMs = () => {
    const names = allPlans.filter((p) => selectedPlans.has(p.id)).map((p) => p.name);
    msText.textContent = names.length ? names.join('、') : '未选择套餐';
    msText.style.color = names.length ? 'var(--text)' : 'var(--muted)';
  };

  const renderMsPanel = () => {
    const old = $('.ms-panel', mask);
    if (old) old.remove();
    if (!allPlans.length) {
      $('.ms', mask).insertAdjacentHTML(
        'beforeend',
        '<div class="ms-panel"><div class="ms-empty">还没有套餐，请先到「套餐」页创建</div></div>',
      );
      return;
    }
    $('.ms', mask).insertAdjacentHTML(
      'beforeend',
      `<div class="ms-panel">${allPlans
        .map(
          (p) => `<label class="check-item ${selectedPlans.has(p.id) ? 'on' : ''}">
        <input type="checkbox" value="${p.id}" ${selectedPlans.has(p.id) ? 'checked' : ''} style="width:auto;margin:0">
        <span style="min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(p.name)}</span>
        <span class="hint" style="margin:0 0 0 auto">${p.quotaGB ? p.quotaGB + 'GB' : '不限'} / ${esc(p.validityLabel || (p.days ? p.days + '天' : '永久'))}</span>
      </label>`,
        )
        .join('')}</div>`,
    );
  };

  msToggle.addEventListener('click', (e) => {
    e.stopPropagation();
    const panel = $('.ms-panel', mask);
    if (panel) panel.remove();
    else renderMsPanel();
  });

  $('#n-plans', mask).addEventListener('change', (e) => {
    if (!e.target.matches('input[type=checkbox]')) return;
    if (e.target.checked) selectedPlans.add(e.target.value);
    else selectedPlans.delete(e.target.value);
    e.target.closest('.check-item').classList.toggle('on', e.target.checked);
    renderMs();
  });

  // 点击别处收起节点套餐下拉。
  // 只处理 #n-plans 自己的面板：早期版本会误删所有 .ms-panel，
  // 把入口的下拉也一并删掉，导致 change 事件还没触发元素就没了。
  const onDocClick = (e) => {
    if (!document.body.contains(mask)) {
      document.removeEventListener('click', onDocClick);
      return;
    }
    if (e.target.closest('#n-plans')) return;
    const panel = $('#n-plans .ms-panel', mask);
    if (panel) panel.remove();
  };
  document.addEventListener('click', onDocClick);

  renderMs();

  /* Hysteria2 混淆密码生成 */
  const genObfs = $('#gen-obfs', mask);
  if (genObfs) {
    genObfs.addEventListener('click', () => {
      const arr = new Uint8Array(12);
      crypto.getRandomValues(arr);
      $('#h-obfs-pass', mask).value = [...arr].map((b) => b.toString(16).padStart(2, '0')).join('');
      toast('已生成随机混淆密码', 'ok');
    });
  }

  /* 中转入口编辑器 */
  const entries = (Array.isArray(state.editingNode && state.editingNode.entries)
    ? state.editingNode.entries
    : []
  ).map((e) => ({
    id: e.id || '',
    name: e.name || '',
    host: e.host || '',
    port: e.port || '',
    // relayId 非空 = 关联「中转」页里的一条规则：host/port 以规则为准（保存时后端会再覆盖一遍）
    relayId: e.relayId || '',
    planIds: Array.isArray(e.planIds) ? e.planIds.slice() : [],
    hidden: !!e.hidden,
  }));

  // 中转规则下拉的数据源：异步拉一次，回来后刷新入口行（弹窗开着时也不丢状态，
  // input 事件已把输入值实时同步进 entries 数组，重建只是重画 DOM）
  let relayRules = (state.data.relayItems || []).slice();
  api('/api/relays')
    .then((d) => {
      relayRules = d.items || [];
      state.data.relayItems = relayRules;
      if ($('.entry-row', mask)) renderEntries();
    })
    .catch(() => {});

  const planOptions = (state.data.planList || []).map((p) => p.id);
  const planNames = new Map((state.data.planList || []).map((p) => [p.id, p.name]));

  // 入口套餐提示固定在列表下方：只要任一入口选了套餐就显示，避免每张卡片重复
  const syncEntryPlanNotice = () => {
    const box = $('#entries-plan-notice', mask);
    if (box) box.classList.toggle('hidden', !entries.some((e) => (e.planIds || []).length));
  };

  const renderEntries = () => {
    const box = $('#entries-list', mask);
    if (!entries.length) {
      box.innerHTML = '<div class="hint" style="margin:0 0 4px">尚未添加入口，订阅将使用节点自身地址。</div>';
      // 删掉最后一个入口也要重算互斥提示 —— 这条 early return 以前直接把提示留在屏幕上
      syncHopGate();
      syncEntryPlanNotice();
      return;
    }
    // 下拉按「中转服务器」分组：同名规则在不同入口机上很常见，组头能区分
    const relayGroups = [];
    const relayByServer = new Map();
    for (const rule of relayRules) {
      const key = rule.serverId || '';
      if (!relayByServer.has(key)) {
        const group = { name: rule.serverName || '中转机', host: rule.serverHost || '', items: [] };
        relayByServer.set(key, group);
        relayGroups.push(group);
      }
      relayByServer.get(key).items.push(rule);
    }

    box.innerHTML = entries
      .map((e, i) => {
        const names = (e.planIds || []).map((pid) => planNames.get(pid)).filter(Boolean);
        const label = names.length ? names.join('、') : '继承节点套餐';
        // 关联了中转规则的入口：host/port 由规则决定（后端保存时也会覆盖一遍），
        // 输入框锁定只防误改 —— 真要改端口去「中转」页改规则，或在下拉里换一条
        const locked = !!e.relayId;
        return `<div class="entry-row" data-i="${i}" style="border:1px solid var(--line);border-radius:10px;padding:11px;margin-bottom:9px">
        <div style="display:flex;gap:8px;align-items:center">
          <span class="drag-handle" draggable="true" title="拖动调整入口顺序（影响订阅里的入口顺序）" style="cursor:grab;color:var(--muted);user-select:none;padding:0 2px;flex-shrink:0">⋮⋮</span>
          <button type="button" class="btn btn-sm btn-ghost e-up" title="上移" ${i === 0 ? 'disabled' : ''} style="padding:2px 6px;flex-shrink:0">↑</button>
          <button type="button" class="btn btn-sm btn-ghost e-down" title="下移" ${i === entries.length - 1 ? 'disabled' : ''} style="padding:2px 6px;flex-shrink:0">↓</button>
          ${e.disabled ? '<span class="badge badge-dim" style="flex-shrink:0" title="关联的中转规则已停用，或手动停用了这个入口">已停用</span>' : ''}
          <input type="text" class="e-name" value="${esc(e.name)}" placeholder="名称，如：广州中转" style="flex:1;min-width:0">
          <select class="e-relay" style="flex:0 0 235px;min-width:0">
            <option value="">手填地址</option>
            ${relayGroups
              .map(
                (g) =>
                  `<optgroup label="${esc(g.name)}${g.host ? ' · ' + esc(g.host) : ''}">
                    ${g.items
                      .map(
                        (r) =>
                          `<option value="${esc(r.id)}" ${e.relayId === r.id ? 'selected' : ''}>${esc(
                            r.name,
                          )} · :${esc(r.listenPort)}</option>`,
                      )
                      .join('')}
                  </optgroup>`,
              )
              .join('')}
          </select>
          <button class="btn btn-sm btn-danger e-del" type="button" style="flex-shrink:0">删</button>
        </div>
        <div style="display:flex;gap:8px;align-items:center;margin-top:9px">
          <input type="text" class="e-host" value="${esc(e.host)}" ${locked ? 'readonly' : ''} ${
            locked ? 'title="地址由中转规则决定：改端口请到「中转」页改规则，或在下拉里换一条"' : 'placeholder="入口地址 1.2.3.4 或域名"'
          } style="flex:1;min-width:0">
          <input type="number" class="e-port" value="${esc(e.port)}" ${locked ? 'readonly' : ''} placeholder="端口" style="flex:0 0 92px">
        </div>
        <div style="display:flex;gap:12px;align-items:center;margin-top:9px;flex-wrap:wrap">
          <label class="ve-label" style="margin:0">
            <input type="checkbox" class="e-hidden" ${e.hidden ? 'checked' : ''} style="width:auto">
            <span style="font-size:12px">在订阅中隐藏此入口</span>
          </label>
          <div class="ms e-ms" style="flex:1;min-width:180px">
            <button type="button" class="ms-toggle e-ms-toggle">
              <span class="ms-text" style="color:${names.length ? 'var(--text)' : 'var(--muted)'}">${esc(label)}</span>
              <span class="caret">▼</span>
            </button>
          </div>
          <span class="hint" style="margin:0;white-space:nowrap">${e.planIds.length ? '' : '不选 = 继承节点套餐'}</span>
        </div>

      </div>`;
      })
      .join('');
    // 行数变了要重算「填了范围还留着几个入口」，否则删光入口后红字还挂着
    syncHopGate();
    syncEntryPlanNotice();
  };

  /* 入口套餐多选下拉：面板按需插入，事件委托到 #entries-list */
  const closeEntryPanels = () => {
    $$('.e-ms-panel', mask).forEach((p) => p.remove());
  };

  const openEntryPanel = (row) => {
    closeEntryPanels();
    const i = Number(row.dataset.i);
    const entry = entries[i];
    const ms = $('.e-ms', row);
    if (!planOptions.length) {
      ms.insertAdjacentHTML('beforeend', '<div class="ms-panel e-ms-panel"><div class="ms-empty">还没有套餐</div></div>');
      return;
    }
    ms.insertAdjacentHTML(
      'beforeend',
      `<div class="ms-panel e-ms-panel">${planOptions
        .map(
          (pid) => `<label class="check-item ${entry.planIds.includes(pid) ? 'on' : ''}">
        <input type="checkbox" value="${pid}" ${entry.planIds.includes(pid) ? 'checked' : ''} style="width:auto;margin:0">
        <span style="min-width:0;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(planNames.get(pid) || pid)}</span>
      </label>`,
        )
        .join('')}</div>`,
    );
  };

  $('#entries-list', mask).addEventListener('click', (e) => {
    const toggle = e.target.closest('.e-ms-toggle');
    if (toggle) {
      e.stopPropagation();
      const row = toggle.closest('.entry-row');
      const hasPanel = $('.e-ms-panel', row);
      closeEntryPanels();
      if (!hasPanel) openEntryPanel(row);
      return;
    }
    if (!e.target.closest('.e-ms-panel')) closeEntryPanels();
  });

  $('#entries-list', mask).addEventListener('change', (e) => {
    if (!e.target.matches('.e-ms-panel input[type=checkbox]')) return;
    const row = e.target.closest('.entry-row');
    const i = Number(row.dataset.i);
    const pid = e.target.value;
    const set = new Set(entries[i].planIds);
    if (e.target.checked) set.add(pid);
    else set.delete(pid);
    entries[i].planIds = [...set];
    syncEntryPlanNotice();

    // 就地更新按钮文案，不重建整行（避免丢失面板状态）
    const names = entries[i].planIds.map((x) => planNames.get(x)).filter(Boolean);
    const txt = $('.e-ms-toggle .ms-text', row);
    txt.textContent = names.length ? names.join('、') : '继承节点套餐';
    txt.style.color = names.length ? 'var(--text)' : 'var(--muted)';
    e.target.closest('.check-item').classList.toggle('on', e.target.checked);
  });

  $('#entry-add', mask).addEventListener('click', () => {
    entries.push({ id: '', name: '', host: '', port: '', relayId: '', planIds: [], hidden: false });
    renderEntries();
  });

  // 下拉选中转规则：地址/端口直接带出并锁定；选回「手填地址」恢复可编辑
  $('#entries-list', mask).addEventListener('change', (e) => {
    if (!e.target.matches('select.e-relay')) return;
    const row = e.target.closest('.entry-row');
    const i = Number(row.dataset.i);
    const rule = relayRules.find((r) => r.id === e.target.value);
    if (rule) {
      entries[i].relayId = rule.id;
      entries[i].host = rule.serverHost || entries[i].host;
      entries[i].port = rule.listenPort;
      if (!entries[i].name) entries[i].name = rule.name;
    } else {
      entries[i].relayId = '';
    }
    renderEntries();
  });

  $('#entries-list', mask).addEventListener('click', (e) => {
    const del = e.target.closest('.e-del');
    if (!del) return;
    entries.splice(Number(del.closest('.entry-row').dataset.i), 1);
    renderEntries();
  });

  $('#entries-list', mask).addEventListener('input', (e) => {
    const row = e.target.closest('.entry-row');
    if (!row) return;
    const i = Number(row.dataset.i);
    const t = e.target;
    if (t.classList.contains('e-name')) entries[i].name = t.value.trim();
    else if (t.classList.contains('e-host')) entries[i].host = t.value.trim();
    else if (t.classList.contains('e-port')) entries[i].port = t.value.trim();
    else if (t.classList.contains('e-hidden')) entries[i].hidden = t.checked;
  });

  // 入口顺序 = 订阅里的入口顺序。拖拽只改数组顺序后重新渲染，
  // data-i 与输入事件索引始终一致，避免拖完 DOM 与 entries 错位。
  const entriesBox = $('#entries-list', mask);
  if (entriesBox) {
    let dragFrom = -1;
    const clearOutline = () => $$('.entry-row', mask).forEach((r) => (r.style.outline = ''));
    entriesBox.addEventListener('dragstart', (e) => {
      const handle = e.target.closest('.drag-handle');
      if (!handle) {
        e.preventDefault();
        return;
      }
      const row = handle.closest('.entry-row');
      dragFrom = Number(row.dataset.i);
      e.dataTransfer.effectAllowed = 'move';
      try {
        e.dataTransfer.setData('text/plain', String(dragFrom));
      } catch {
        /* 某些浏览器/iframe 里不允许 setData，dragstart 本身已够用 */
      }
    });
    entriesBox.addEventListener('dragover', (e) => {
      const row = e.target.closest('.entry-row');
      if (!row || dragFrom < 0) return;
      e.preventDefault();
      e.dataTransfer.dropEffect = 'move';
      clearOutline();
      row.style.outline = '1px dashed var(--accent)';
    });
    entriesBox.addEventListener('dragleave', (e) => {
      const row = e.target.closest('.entry-row');
      if (row) row.style.outline = '';
    });
    entriesBox.addEventListener('drop', (e) => {
      const row = e.target.closest('.entry-row');
      if (!row || dragFrom < 0) return;
      e.preventDefault();
      const to = Number(row.dataset.i);
      if (Number.isFinite(to) && to !== dragFrom) {
        const [moved] = entries.splice(dragFrom, 1);
        entries.splice(to, 0, moved);
        renderEntries();
      }
      dragFrom = -1;
      clearOutline();
    });
    entriesBox.addEventListener('dragend', () => {
      dragFrom = -1;
      clearOutline();
    });
    // 移动端兜底：↑ / ↓ 按钮同样重排 entries，重渲染后行索引一致
    entriesBox.addEventListener('click', (e) => {
      const up = e.target.closest('.e-up');
      const down = e.target.closest('.e-down');
      if (!up && !down) return;
      const row = (up || down).closest('.entry-row');
      if (!row) return;
      const i = Number(row.dataset.i);
      const j = up ? i - 1 : i + 1;
      if (j < 0 || j >= entries.length) return;
      [entries[i], entries[j]] = [entries[j], entries[i]];
      renderEntries();
    });
  }

  renderEntries();
  state.entryDraft = entries;

  sync();
}

function readNodeForm(mask) {
  const v = (id) => ($(id, mask) ? $(id, mask).value.trim() : '');
  const mode = $('#n-mode button.on', mask).dataset.mode;

  // 导入分享：字段全部来自链接解析，表单只回传链接与通用项。
  // 名称留空交给后端用链接 fragment；服务端会解析失败逐条回报
  if (mode === 'imported') {
    const draftI = state.entryDraft || [];
    const badI = draftI.find((e) => !e.host);
    if (badI) {
      throw new Error(`中转入口「${badI.name || '未命名'}」还没有填地址，请补上或删除该行`);
    }
    return {
      mode,
      name: v('#n-name'),
      links: $('#n-links', mask) ? $('#n-links', mask).value.trim() : '',
      planIds: [...(state.planDraft || [])],
      entries: draftI.filter((e) => e.host),
      enabled: $('#n-enabled', mask).checked,
      hidden: $('#n-hidden', mask).checked,
    };
  }

  const protocol = v('#n-protocol');
  const security = protocol === 'hysteria2' ? 'tls' : v('#n-security');
  const certMode = v('#n-certmode') || 'path';

  // 引用证书时 SNI 必须落在证书域名里：填 a.com 却挂 b.com 的证书，
  // 面板这边看着一切正常，客户端握手才报「证书不匹配」。服务端也拦一道，这里先给即时反馈。
  // 只有真的用得上 SNI 的模式才校验（reality 用 r-names、无加密根本不用证书）
  if (certMode === 'ref' && (protocol === 'hysteria2' || security === 'tls')) {
    const c = (state.data.certList || []).find((x) => x.id === v('#n-certref'));
    const sni = v('#n-sni');
    if (c && sni && !sniInDomains(c.domains, sni)) {
      throw new Error(
        `SNI「${sni}」不在这张证书的域名里（${c.domains.join('、')}），客户端会报证书不匹配`,
      );
    }
  }

  const draft = state.entryDraft || [];
  // 入口必须填地址：地址为空的条目会被服务端丢弃，这里提前拦下来并说清楚
  const bad = draft.find((e) => !e.host);
  if (bad) {
    throw new Error(`中转入口「${bad.name || '未命名'}」还没有填地址，请补上或删除该行`);
  }

  // 分段控件的当前值：读一次缓存，别像旧写法那样三次重复查询选择器
  const kernelBtn = $('#n-kernel button.on', mask);
  const kernel = kernelBtn && kernelBtn.dataset.kernel === 'singbox' ? 'singbox' : 'xray';
  const veEl = $('#n-ve', mask);
  const payload = {
    name: v('#n-name'),
    mode,
    // 独立节点自选内核（0.2.1 起 sing-box 也承载 Hysteria2，hy2 选 sing-box 时
    // 由 sing-box 入站承载，不再有 streamd 实例）；
    // server/imported 模式服务端忽略该字段（跟随宿主 / 无 agent）
    kernel: mode === 'standalone' ? kernel : 'xray',
    ipMode: $('#n-ipmode button.on', mask).dataset.ipmode,
    serverId: v('#n-server'),
    address: v('#n-address'),
    protocol,
    port: Number(v('#n-port')),
    enabled: $('#n-enabled', mask).checked,
    hidden: $('#n-hidden', mask).checked,
    // 出站强制 IPv4：对所有协议通用（Xray 走独立 freedom 出站，HY2 走 direct mode 4）
    forceV4: $('#n-force-v4', mask).checked,
    fp: v('#n-fp'),
    // sing-box 内核下 #n-ve 被 disabled（不支持 mlkem768），连同勾选值一起忽略
    vlessEncryption: protocol === 'vless' && !veEl.disabled ? veEl.checked : false,
    entries: draft.filter((e) => e.host),
    planIds: [...(state.planDraft || [])],
    certMode,
    certId: v('#n-certref'),
    certFile: v('#n-cert'),
    keyFile: v('#n-key'),
    certPem: v('#n-certpem'),
    keyPem: v('#n-keypem'),
    selfCN: v('#n-selfcn'),
  };

  if (protocol === 'hysteria2') {
    // 与中转入口互斥：客户端连的是入口机，落地机的转发表看不到这批流量，
    // 范围填了也不生效，还白占上千个端口。表单里已经禁用「添加入口」，
    // 这里兜住「先有入口、后填范围」的顺序。
    const hopRange = v('#h-hop');
    const hopEntries = draft.filter((e) => e.host);
    if (hopRange && hopEntries.length) {
      throw new Error(
        `端口跳跃与中转入口互斥：该节点还有 ${hopEntries.length} 个中转入口，请删掉入口或清空跳跃范围`,
      );
    }
    Object.assign(payload, {
      network: 'tcp',
      security: 'tls',
      sni: v('#n-sni'),
      // 承载方式（0.2.3）：hysteria（默认，独立 streamd 实例）| singbox（sing-box 入站，
      // 不支持伪装站点与 forceV4）。机器内核是 xray 时服务端会静默归 hysteria
      // （编译层 hyViaSingbox 的前提判断——一台机器只跑一个节点内核）
      hy2Via: ($('#h-via button.on', mask) || {}).dataset &&
              $('#h-via button.on', mask).dataset.via === 'singbox' ? 'singbox' : 'hysteria',
      hy2: {
        obfs: v('#h-obfs'),
        obfsPassword: v('#h-obfs-pass'),
        upMbps: Number(v('#h-up')) || 100,
        downMbps: Number(v('#h-down')) || 200,
        // sing-box 入站承载时不支持伪装站点（输入已被禁用，这里直接清空）
        maskUrl: $('#h-mask', mask).disabled ? '' : v('#h-mask'),
        // 端口跳跃：空字符串 = 关闭。合法性由服务端统一校验（hopError），
        // 这里不拦，让用户看到具体报错而不是「保存没反应」
        hop: v('#h-hop'),
        hopInterval: Number(v('#h-hop-int')) || 30,
      },
    });
  } else {
    Object.assign(payload, {
      network: v('#n-network'),
      path: v('#n-path'),
      host: v('#n-host'),
      security,
      method: v('#n-method') || 'aes-256-gcm',
      password: v('#n-password'),
    });
    if (security === 'tls') {
      Object.assign(payload, { sni: v('#n-sni') });
    } else if (security === 'reality') {
      Object.assign(payload, {
        sni: String(v('#r-names')).split(',')[0].trim(),
        reality: {
          dest: v('#r-dest'),
          serverNames: v('#r-names'),
          privateKey: $('#r-priv', mask).textContent.trim(),
          publicKey: $('#r-pub', mask).textContent.trim(),
          shortId: v('#r-sid'),
          flow: v('#r-flow'),
          strictMode: $('#r-strict', mask).checked,
        },
      });
    }
  }

  return payload;
}

/**
 * Reality 节点提交前兜底：密钥为空就补一对。
 * 服务端会原样保存空私钥，写进配置后 xray 直接起不来（privateKey 解析失败），
 * 订阅里也会是一条 pbk 为空的废链接 —— 与其让用户事后排查，不如提交前就填上。
 */
async function ensureRealityKeys(payload) {
  if (payload.protocol === 'hysteria2' || payload.security !== 'reality') return;
  const r = payload.reality || {};
  if (r.privateKey && r.publicKey) return;
  const k = await api('/api/reality/keys', { method: 'POST' });
  payload.reality = {
    ...r,
    privateKey: r.privateKey || k.privateKey,
    publicKey: r.publicKey || k.publicKey,
    shortId: r.shortId || k.shortId,
  };
}

async function nodeNewFlow(template) {
  const copy = !!template;
  // 复制时把模板挂在 editingNode 上：bindNodeForm 靠它读 planIds / entries，
  // 但 nodeForm 只看 id —— 模板的 id 是空的，所以表单仍然是「新增」
  state.editingNode = template || null;
  state.entryDraft = ((template && template.entries) || []).map((e) => ({ ...e }));
  state.planDraft = new Set((template && template.planIds) || []);
  const mask = openModal({
    title: copy ? '复制节点 · ' + (template.copyFrom || template.name) : '新增节点',
    wide: true,
    body: nodeForm(template || null, state.data.serverList || []),
    okText: copy ? '复制' : '创建',
    onOk: async (m) => {
      const payload = readNodeForm(m);
      // 导入分享走批量导入接口：一条链接一个节点，失败逐条回报，不走单节点创建
      if (payload.mode === 'imported') {
        if (!payload.links) throw new Error('请粘贴分享链接（每行一条）');
        const r = await api('/api/nodes/import', { method: 'POST', body: JSON.stringify(payload) });
        toast(
          `已导入 ${r.count} 个节点${r.failed.length ? `，${r.failed.length} 条失败（${r.failed[0].error}）` : ''}`,
          r.failed.length ? 'warn' : 'ok',
        );
        render();
        return;
      }
      if (!payload.name) throw new Error('请填写节点名称');
      await ensureRealityKeys(payload);
      const r = await api('/api/nodes', { method: 'POST', body: JSON.stringify(payload) });
      toast(copy ? '节点已复制' : '节点已创建', 'ok');
      // 特权端口之类的提醒：保存是成功的，只是有件事该让用户知道
      if (r.warnings && r.warnings.length) toast(r.warnings.join('；'), 'warn');
      render();
    },
  });
  bindNodeForm(mask);
}

async function nodeEditFlow(id) {
  const n = state.data.nodes.find((x) => x.id === id);
  if (!n) return;
  state.editingNode = n;
  state.entryDraft = (n.entries || []).map((e) => ({ ...e }));
  const mask = openModal({
    title: '编辑节点 · ' + n.name,
    wide: true,
    body: nodeForm(n, state.data.serverList || []),
    onOk: async (m) => {
      const payload = readNodeForm(m);
      // 分享节点的编辑：名称 + 重新粘贴的链接（可选）+ 套餐 / 入口 / 启停，
      // 后端在 links 非空时重新解析并覆盖解析字段
      if (payload.mode === 'imported') {
        if (!payload.name) throw new Error('请填写节点名称');
        const r = await api('/api/nodes/' + id, { method: 'PUT', body: JSON.stringify(payload) });
        toast('已保存', 'ok');
        if (r.warnings && r.warnings.length) toast(r.warnings.join('；'), 'warn');
        render();
        return;
      }
      if (!payload.name) throw new Error('请填写节点名称');
      await ensureRealityKeys(payload);
      const r = await api('/api/nodes/' + id, { method: 'PUT', body: JSON.stringify(payload) });
      toast('已保存', 'ok');
      if (r.warnings && r.warnings.length) toast(r.warnings.join('；'), 'warn');
      render();
    },
  });
  bindNodeForm(mask);
}

async function nodePreviewFlow(id) {
  const d = await api('/api/nodes/' + id + '/preview');
  if (d.kind === 'hysteria2') {
    openModal({
      title: 'Hysteria2 配置预览',
      wide: true,
      footer: false,
      body: `<p class="hint" style="margin:0 0 10px">该 YAML 将写入服务器 /etc/hysteria/node-&lt;id&gt;.yaml，当前注入 ${d.users} 位可用用户。</p>
        <pre class="code" style="max-height:420px;overflow:auto">${esc(d.yaml)}</pre>`,
    });
    return;
  }
  openModal({
    title: '节点配置预览',
    wide: true,
    footer: false,
    body: `<p class="hint" style="margin:0 0 10px">该入站将下发给服务器，当前注入 ${d.users} 位可用用户。</p>
      <pre class="code" style="max-height:420px;overflow:auto">${esc(JSON.stringify(d.inbound, null, 2))}</pre>`,
  });
}

async function nodeDeployFlow(id) {
  const n = state.data.nodes.find((x) => x.id === id);
  if (!n) return;
  const cmd = rootShCmd(`${location.origin}/api/nodes/${n.id}/install?token=${n.token}`, '', 'np-node-setup.sh');

  // 0.1.54 起独立节点与服务器统一伪装：目录 / 服务名固定是 logsync
  const alias = 'logsync';
  const unit = 'logsync';
  const pad = (c) => c + ' '.repeat(Math.max(1, 38 - c.length));
  const lastTip =
    n.protocol === 'hysteria2'
      ? pad(`ls /run/${alias}/`) + '# Hysteria2 实例 pid'
      : pad('systemctl status webcore') + '# 内核服务状态（Xray / sing-box 都叫它）';

  const mask = openModal({
    title: '独立部署 · ' + n.name,
    wide: true,
    footer: false,
    body: `
      <p class="hint" style="margin:0 0 10px">在 <b>${esc(n.host || '待上报地址')}</b> 的终端执行（root 账号，或有 sudo 的账号 —— <b>有 sudo 时脚本会自己提权</b>；两者都没有就先 <code>su -</code>）：</p>

      <div class="hint" style="margin:0 0 8px">
        统一安装为 <code>/opt/logsync</code>，服务名 <code>logsync</code>。
        早期按默认名装过的机器，重跑一次本命令会自动停用旧的 <code>nodepanel-agent</code>
        （新服务没起来会把旧的拉回来，不会失联）。
      </div>
      <div class="hint" style="margin:0 0 12px">
        执行中可随时 <code>Ctrl-C</code> 中断；脚本是幂等的，重跑同一条命令即可继续。
      </div>

      <div class="code-wrap">
        <pre class="code">${esc(cmd)}</pre>
        <button class="btn btn-sm btn-primary copy-btn" data-copy="${esc(cmd)}">复制</button>
      </div>
      <div style="display:flex;gap:18px;margin:18px 0 14px">
        <div><div class="hint" style="margin:0 0 3px">协议</div><b>${esc(n.protocol)}</b></div>
        <div><div class="hint" style="margin:0 0 3px">端口</div><b>${n.port}</b></div>
        <div><div class="hint" style="margin:0 0 3px">状态</div><b style="color:${n.online ? 'var(--ok)' : 'var(--muted)'}">${n.online ? '在线' : '离线'}</b></div>
      </div>
      <div class="code" style="white-space:pre-wrap"># 部署完成后
${pad(`journalctl -u ${unit} -f`)}# 查看日志（systemd）
${pad(`tail -f /var/log/${alias}/agent.log`)}# 查看日志（Alpine / cron）
${pad(`systemctl stop ${unit}`)}# 停止 agent（systemd）
${pad(`rc-service ${unit} stop`)}# 停止 agent（Alpine）
${pad(`sh /opt/${alias}/uninstall.sh`)}# 卸载本机 agent（保留日志与备份）
${pad(`sh /opt/${alias}/uninstall.sh --purge`)}# 彻底清理（连日志一起删）
${lastTip}</div>
      <p class="hint" style="margin-top:14px">
        独立节点使用自己的 token 拉取配置，与服务器 agent 互不影响。修改节点后同样 60 秒内自动生效。
      </p>
      <div id="relay-box"></div>`,
  });

  /* 中转入口：为每个入口生成 L4 转发脚本 */
  const entries = (n.entries || []).filter((e) => e.host);
  // 这里原来写的是 modalEl —— 一个从未定义过的变量。中性节点走不到这段所以没暴露，
  // 一旦节点配了中转入口就会 ReferenceError，整个诊断弹窗后半段直接崩。
  const box = $('#relay-box', mask);
  if (entries.length) {
    box.innerHTML = `
      <div class="section-title">中转部署</div>
      <p class="hint" style="margin:0 0 12px">
        在入口机器上<b>以 root 执行</b>对应脚本（没有 sudo 的系统先 <code>su -</code>），把该端口的流量 DNAT 到 <b>${esc(n.host || '本节点')}:${n.port}</b>。
        入口不解析协议，TLS / Reality / Hysteria2 均适用，流量仍记在本节点上。
      </p>
      <div id="relay-list" style="display:flex;flex-direction:column;gap:8px">
        ${entries
          .map(
            (e) => `<div style="display:flex;gap:8px;align-items:center">
          <span class="chip" style="flex:0 0 108px">${esc(e.name || '入口')}</span>
          <span class="mono" style="flex:1;font-size:12px;color:var(--text-dim)">${esc(e.host)}${e.port ? ':' + e.port : ''}</span>
          <button class="btn btn-sm" data-relay="${esc(e.id)}" data-host="${esc(e.host)}" data-port="${e.port || n.port}">生成脚本</button>
        </div>`,
          )
          .join('')}
      </div>
      <div id="relay-out" style="margin-top:12px"></div>`;

    box.addEventListener('click', async (e) => {
      const btn = e.target.closest('[data-relay]');
      if (!btn) return;
      await withLoading(
        btn,
        async () => {
          const out = $('#relay-out', box);
          out.innerHTML = '<div class="hint">正在生成…</div>';
          try {
            const q = new URLSearchParams({
              to: n.host || '',
              port: btn.dataset.port,
              label: `${n.name} · ${btn.dataset.host}`,
              proto: n.protocol === 'hysteria2' ? 'both' : 'tcp',
            });
            // 该接口返回纯文本脚本，不能走 api()
            const res = await fetch('/api/relay/script?' + q.toString(), {
              headers: { Authorization: 'Bearer ' + state.token },
            });
            if (!res.ok) {
              const err = await res.json().catch(() => ({}));
              throw new Error(err.error || '生成失败');
            }
            const script = await res.text();
            out.innerHTML = `<div class="code-wrap">
              <pre class="code">${esc(script)}</pre>
              <button class="btn btn-sm btn-primary copy-btn" data-copy="${esc(script)}">复制</button>
            </div>`;
          } catch (err) {
            out.innerHTML = `<div class="hint">生成失败：${esc(err.message)}</div>`;
          }
        },
        '生成中',
      );
    });
  } else {
    box.innerHTML = `
      <div class="section-title">中转部署</div>
      <p class="hint" style="margin:0">
        该节点还没有配置中转入口。在「编辑节点 → 中转入口」里添加入口地址后，这里会为每个入口生成转发脚本。
      </p>`;
  }
}
/* --------------------------- 外部订阅管理（0.1.42） --------------------------- */

/**
 * 外部订阅弹窗：一行一条机场订阅 URL，拉取结果与自建节点合并输出到订阅。
 * 列表内操作（拉取 / 启停 / 删除）就地反馈；「添加」走弹窗的确认按钮。
 */
async function extsubsFlow() {
  const d = await api('/api/extsubs');
  const items = d.items || [];

  const rowHtml = items.length
    ? items
        .map((s) => {
          const lf = s.lastFetch || {};
          const status = !s.enabled
            ? '<span class="badge badge-dim">已停用</span>'
            : lf.ok
              ? `<span class="badge badge-ok"><i class="dot"></i>${lf.count} 个节点</span>`
              : lf.at
                ? `<span class="badge badge-warn" title="${esc(lf.error || '')}">拉取失败</span>`
                : '<span class="badge badge-dim">未拉取</span>';
          return `<div class="entry-row" style="border:1px solid var(--line);border-radius:10px;padding:11px;margin-bottom:9px">
        <div style="display:flex;gap:8px;align-items:center;flex-wrap:wrap">
          <b style="flex:0 0 auto;max-width:180px;overflow:hidden;text-overflow:ellipsis;white-space:nowrap">${esc(s.name)}</b>
          ${status}
          <span class="mono" style="flex:1;min-width:160px;font-size:12px;color:var(--text-dim);overflow:hidden;text-overflow:ellipsis;white-space:nowrap" title="${esc(s.url)}">${esc(s.url)}</span>
          <button class="btn btn-sm btn-ghost" data-xact="fetch" data-id="${s.id}">拉取</button>
          <button class="btn btn-sm btn-ghost" data-xact="toggle" data-id="${s.id}">${s.enabled ? '停用' : '启用'}</button>
          <button class="btn btn-sm btn-danger" data-xact="del" data-id="${s.id}">删</button>
        </div>
        <div class="hint" style="margin:6px 0 0">${
          lf.at
            ? `最近拉取 ${esc(String(lf.at).slice(0, 19).replace('T', ' '))}${lf.error ? ' · ' + esc(lf.error) : ''}`
            : '还没有拉取过，点「拉取」验证地址可用'
        }</div>
      </div>`;
        })
        .join('')
    : '<div class="hint" style="margin:0 0 6px">还没有外部订阅。添加机场订阅链接后，它的节点会追加在自建节点后面输出到所有订阅格式。</div>';

  const mask = openModal({
    title: '外部订阅',
    wide: true,
    okText: '添加',
    body: `
      <div class="form-row">
        <div class="field">
          <label>名称</label>
          <input type="text" id="x-name" placeholder="如：某机场 HK">
        </div>
        <div class="field">
          <label>订阅地址</label>
          <input type="text" id="x-url" placeholder="https://example.com/api/v1/client/subscribe?token=...">
        </div>
      </div>
      <p class="hint" style="margin:0 0 14px">
        面板每 5 分钟自动拉取一次，节点追加在自建节点后面输出（Base64 / Clash / sing-box 三种格式都会带上）。
        停用或删除后立即从订阅里消失；拉取失败时沿用上一次的节点列表，不会清空订阅。
      </p>
      <div class="section-title">已添加（${items.length}）</div>
      <div id="x-list">${rowHtml}</div>`,
    onOk: async (m) => {
      const name = $('#x-name', m).value.trim();
      const url = $('#x-url', m).value.trim();
      if (!name) throw new Error('请填写名称');
      if (!url) throw new Error('请填写订阅地址');
      await api('/api/extsubs', { method: 'POST', body: JSON.stringify({ name, url }) });
      toast('已添加，正在后台拉取', 'ok');
      render();
    },
  });

  $('#x-list', mask).addEventListener('click', async (e) => {
    const btn = e.target.closest('[data-xact]');
    if (!btn) return;
    const id = btn.dataset.id;
    const act = btn.dataset.xact;
    const row = items.find((x) => x.id === id);
    if (!row) return;

    if (act === 'del') {
      confirmDialog('删除外部订阅', `确定删除「${row.name}」？它的节点会立即从所有订阅里消失。`, async () => {
        await api('/api/extsubs/' + id, { method: 'DELETE' });
        toast('已删除', 'ok');
        closeModal();
        extsubsFlow();
      });
      return;
    }

    await withLoading(
      btn,
      async () => {
        if (act === 'fetch') {
          const r = await api('/api/extsubs/' + id + '/fetch', { method: 'POST' });
          if (r.ok) toast(`拉取成功，${r.count} 个节点`, 'ok');
          else toast(`拉取失败：${r.error}`, 'err');
        } else if (act === 'toggle') {
          await api('/api/extsubs/' + id, {
            method: 'PUT',
            body: JSON.stringify({ enabled: !row.enabled }),
          });
          toast(row.enabled ? '已停用，订阅里不再输出该订阅的节点' : '已启用，稍后自动拉取', 'ok');
        }
        closeModal();
        extsubsFlow();
      },
      act === 'fetch' ? '拉取中' : '处理中',
    );
  });
}
