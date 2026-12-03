import { useCallback, useEffect } from 'react';
import { ReactFlow, ReactFlowProvider, useNodesState, useEdgesState, Background, Controls, MiniMap, Panel, useReactFlow } from '@xyflow/react';
import type { Node, Edge } from '@xyflow/react';
import '@xyflow/react/dist/style.css';
import { getInitialElements } from './schema-adapter';
import { getLayoutedElements } from './layout';
import ModuleNode from './ModuleNode';
import './index.css';

const nodeTypes = {
  moduleNode: ModuleNode,
};

function Flow() {
  const [nodes, setNodes, onNodesChange] = useNodesState<Node>([]);
  const [edges, setEdges, onEdgesChange] = useEdgesState<Edge>([]);
  const { fitView } = useReactFlow();

  const processLayout = useCallback(async (currentNodes: Node[], currentEdges: Edge[]) => {
    // Determine visibility based on parent's expanded state
    const processedNodes = currentNodes.map(n => {
      let isHidden = false;
      let p = n.parentId;
      while (p) {
        const parentNode = currentNodes.find(pn => pn.id === p);
        if (parentNode && !parentNode.data.isExpanded) {
          isHidden = true;
          break;
        }
        p = parentNode?.parentId;
      }
      return { ...n, hidden: isHidden };
    });

    // Edges connected to hidden nodes should also be hidden or re-routed
    const processedEdges = currentEdges.map(e => {
      const srcNode = processedNodes.find(n => n.id === e.source);
      const tgtNode = processedNodes.find(n => n.id === e.target);
      const hidden = !srcNode || srcNode.hidden || !tgtNode || tgtNode.hidden;
      return { ...e, hidden };
    });

    const layouted = await getLayoutedElements(processedNodes, processedEdges);
    setNodes(layouted.nodes);
    setEdges(layouted.edges);
    
    setTimeout(() => {
      fitView({ duration: 800, padding: 0.2 });
    }, 100);
  }, [setNodes, setEdges, fitView]);

  useEffect(() => {
    const { initialNodes, initialEdges } = getInitialElements();
    processLayout(initialNodes, initialEdges);
  }, [processLayout]);

  const onNodeExpand = (nodeId: string, expanded: boolean) => {
    const newNodes = nodes.map(n => {
      if (n.id === nodeId) {
        return { ...n, data: { ...n.data, isExpanded: expanded } };
      }
      return n;
    });
    processLayout(newNodes, edges);
  };

  const exportSVG = () => {
    // Minimal SVG export implementation for MVP
    const svgEl = document.querySelector('.react-flow__viewport');
    if (!svgEl) return;
    const svgData = new XMLSerializer().serializeToString(svgEl);
    const blob = new Blob([`<svg xmlns="http://www.w3.org/2000/svg" width="2000" height="2000">${svgData}</svg>`], {type: "image/svg+xml;charset=utf-8"});
    const url = URL.createObjectURL(blob);
    const link = document.createElement("a");
    link.href = url;
    link.download = "diagram.svg";
    document.body.appendChild(link);
    link.click();
    document.body.removeChild(link);
  };

  // Provide toggle to child node
  const nodesWithCallbacks = nodes.map(n => ({
    ...n,
    data: {
      ...n.data,
      onExpand: onNodeExpand
    }
  }));

  return (
    <div style={{ width: '100vw', height: '100vh', background: '#0f172a' }}>
      <ReactFlow
        nodes={nodesWithCallbacks}
        edges={edges}
        onNodesChange={onNodesChange}
        onEdgesChange={onEdgesChange}
        nodeTypes={nodeTypes}
        fitView
        colorMode="dark"
        minZoom={0.05}
      >
        <Background gap={24} size={2} color="#334155" />
        <Controls />
        <MiniMap nodeColor="#3b82f6" maskColor="rgba(15, 23, 42, 0.7)" />
        <Panel position="top-right">
          <div className="panel">
            <h1 className="title">RTL Viewer</h1>
            <p className="subtitle">XChaCha20-Poly1305 AEAD</p>
            <button className="btn" onClick={exportSVG}>Export SVG</button>
          </div>
        </Panel>
      </ReactFlow>
    </div>
  );
}

export default function App() {
  return (
    <ReactFlowProvider>
      <Flow />
    </ReactFlowProvider>
  );
}
