import React from 'react';
import { Handle, Position } from '@xyflow/react';

export default function ModuleNode({ data, id }: any) {
  const { label, moduleName, ports, isExpanded, hasChildren, onExpand } = data;

  // Separate ports
  const inPorts = ports?.filter((p: any) => p.direction === 'in') || [];
  const outPorts = ports?.filter((p: any) => p.direction === 'out') || [];

  return (
    <div className={`module-node ${isExpanded ? 'expanded' : 'collapsed'}`}>
      <div className="node-header">
        <div className="node-title">
          <span className="inst-name">{label}</span>
          <span className="mod-name">({moduleName})</span>
        </div>
        {hasChildren && (
          <button 
            className="expand-btn"
            onClick={(e) => {
              e.stopPropagation();
              onExpand(id, !isExpanded);
            }}
          >
            {isExpanded ? '−' : '+'}
          </button>
        )}
      </div>

      {!isExpanded && (
        <div className="node-ports">
          <div className="ports-col in">
            {inPorts.map((p: any) => (
              <div key={p.name} className="port">
                <Handle type="target" position={Position.Left} id={p.name} className="handle" />
                <span className="port-name">{p.name}</span>
                {p.width > 1 && <span className="port-width">[{p.width}]</span>}
              </div>
            ))}
          </div>
          <div className="ports-col out">
            {outPorts.map((p: any) => (
              <div key={p.name} className="port">
                <span className="port-name">{p.name}</span>
                {p.width > 1 && <span className="port-width">[{p.width}]</span>}
                <Handle type="source" position={Position.Right} id={p.name} className="handle" />
              </div>
            ))}
          </div>
        </div>
      )}
    </div>
  );
}
