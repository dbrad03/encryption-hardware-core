import ELK from 'elkjs/lib/elk.bundled.js';
import { Node, Edge } from '@xyflow/react';

const elk = new ELK();

export const getLayoutedElements = async (nodes: Node[], edges: Edge[]) => {
  // Filter out hidden nodes
  const visibleNodes = nodes.filter(n => !n.hidden);
  const visibleEdges = edges.filter(e => !e.hidden);

  const elkNodes: any[] = [];
  const nodeMap = new Map();

  visibleNodes.forEach(n => {
    const elkNode: any = {
      id: n.id,
      width: n.data.hasChildren && n.data.isExpanded ? 600 : 250,
      height: n.data.hasChildren && n.data.isExpanded ? 400 : 150,
      labels: [{ text: n.data.label }],
      layoutOptions: {
        'elk.padding': '[top=50,left=50,bottom=50,right=50]',
        'elk.direction': 'RIGHT'
      }
    };
    nodeMap.set(n.id, elkNode);
  });

  // Build hierarchy
  const roots: any[] = [];
  visibleNodes.forEach(n => {
    const elkNode = nodeMap.get(n.id);
    if (n.parentId && nodeMap.has(n.parentId)) {
      const parent = nodeMap.get(n.parentId);
      if (!parent.children) parent.children = [];
      parent.children.push(elkNode);
    } else {
      roots.push(elkNode);
    }
  });

  const elkEdges = visibleEdges.map(e => ({
    id: e.id,
    sources: [e.source],
    targets: [e.target]
  }));

  const graph = {
    id: 'root',
    layoutOptions: {
      'elk.algorithm': 'layered',
      'elk.layered.spacing.nodeNodeBetweenLayers': '100',
      'elk.spacing.nodeNode': '80',
      'elk.direction': 'RIGHT',
      'elk.hierarchyHandling': 'INCLUDE_CHILDREN'
    },
    children: roots,
    edges: elkEdges
  };

  try {
    const layoutedGraph = await elk.layout(graph);
    
    // Apply layout to nodes
    const applyLayout = (elkNode: any, parentX = 0, parentY = 0) => {
      const n = nodes.find(node => node.id === elkNode.id);
      if (n) {
        // Elk returns relative positions, React Flow expects relative to parent
        n.position = { x: elkNode.x, y: elkNode.y };
        if (elkNode.width && elkNode.height) {
          n.style = { ...n.style, width: elkNode.width, height: elkNode.height };
        }
      }
      if (elkNode.children) {
        elkNode.children.forEach((c: any) => applyLayout(c, elkNode.x, elkNode.y));
      }
    };
    
    if (layoutedGraph.children) {
      layoutedGraph.children.forEach(c => applyLayout(c, 0, 0));
    }

    return { nodes: [...nodes], edges: [...edges] };
  } catch (e) {
    console.error('ELK layout failed', e);
    return { nodes, edges };
  }
};
