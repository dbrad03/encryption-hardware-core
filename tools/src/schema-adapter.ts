import graphData from '../../design_graph.json';
import { Node, Edge } from '@xyflow/react';

export function getInitialElements() {
  const nodes: Node[] = [];
  const edges: Edge[] = [];
  const modules = graphData.modules as Record<string, any>;

  function traverse(inst: any, parentId?: string) {
    const id = parentId ? `${parentId}.${inst.instance}` : inst.instance;
    const mod = modules[inst.module];
    
    nodes.push({
      id,
      parentId,
      type: 'moduleNode',
      position: { x: 0, y: 0 },
      data: {
        id,
        label: inst.instance,
        moduleName: inst.module,
        ports: mod ? mod.ports : [],
        isExpanded: parentId ? false : true,
        hasChildren: !!(inst.children && inst.children.length > 0)
      }
    });

    if (inst.children) {
      inst.children.forEach((child: any) => traverse(child, id));
    }
  }

  traverse(graphData.hierarchy);

  let edgeCounter = 0;
  const addEdge = (src: string, srcPort: string, tgt: string, tgtPort: string, bus = false, label = '') => {
    edges.push({
      id: `e${edgeCounter++}`,
      source: src,
      target: tgt,
      sourceHandle: srcPort,
      targetHandle: tgtPort,
      type: 'default',
      data: { bus, label },
      animated: true,
      style: { strokeWidth: bus ? 3 : 1 }
    });
  };

  // Primary datapath
  addEdge('TOP', 's_axis_tdata', 'TOP.u_core', 's_axis_tdata', true, 's_axis (in)');
  addEdge('TOP.u_core.u_ks', 'm_axis_tdata', 'TOP.u_core.u_xor', 's_axis_ks_tdata', true, 'ks stream');
  addEdge('TOP.u_core', 's_axis_tdata', 'TOP.u_core.u_xor', 's_axis_pt_tdata', true, 'payload');
  addEdge('TOP.u_core.u_xor', 'm_axis_ct_tdata', 'TOP.u_core.u_poly', 's_axis_tdata', true, 'TEE');
  addEdge('TOP.u_core.u_xor', 'm_axis_ct_tdata', 'TOP.u_core', 'm_axis_tdata', true, 'ct out');
  addEdge('TOP.u_core.u_poly', 'tag', 'TOP.u_core', 'tag', true, 'tag');

  // Key setup path
  addEdge('TOP.u_core', 'key', 'TOP.u_core.u_hchacha', 'key', true, 'key');
  addEdge('TOP.u_core', 'nonce', 'TOP.u_core.u_hchacha', 'nonce_first16', true, 'nonce');
  addEdge('TOP.u_core.u_hchacha', 'subkey', 'TOP.u_core.u_ks', 'subkey', true, 'subkey');
  
  // Auth path decrypt
  addEdge('TOP.u_core', 'tag_received', 'TOP.u_core.u_tc', 'tag_received', true, 'tag rx');
  addEdge('TOP.u_core.u_poly', 'tag', 'TOP.u_core.u_tc', 'tag_computed', true, 'tag computed');
  addEdge('TOP.u_core.u_tc', 'match', 'TOP.u_core', 'auth_ok', false, 'match');

  return { initialNodes: nodes, initialEdges: edges };
}
