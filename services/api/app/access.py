"""Administrative RBAC endpoints. User management is a trusted privilege."""
import asyncio
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import Field

from . import db, passwords
from .schemas import Credentials, Strict
from .security import CurrentUser, access_user, audit, client_ip, hash_password

router = APIRouter(prefix="/api/admin")
Operator = Annotated[CurrentUser, Depends(access_user)]
Name = Annotated[str, Field(pattern=r"^[a-zA-Zа-яА-ЯёЁ0-9_-]{1,40}$")]


class Role(Strict):
    name: Name
    permissions: list[Literal["users.manage", "events.write", "status.read"]] = Field(max_length=3)


class NewUser(Credentials):
    role: Name


class Assignment(Strict):
    role: Name
    blocked: bool


@router.get("/access")
async def overview(operator: Operator):
    roles = await db.run(lambda c: c.fetch("SELECT name,permissions FROM roles ORDER BY name"))
    users = await db.run(lambda c: c.fetch("SELECT id,email,role,blocked FROM users ORDER BY id DESC"))
    return {"roles": list(map(dict, roles)), "users": list(map(dict, users))}


@router.post("/roles")
async def save_role(body: Role, request: Request, operator: Operator):
    if body.name.lower() in ("admin", "user"):
        raise HTTPException(403, "Системная роль защищена")
    if operator.role != "admin":
        raise HTTPException(403, "Роли определяет администратор")
    await db.run(lambda c: c.execute(
        "INSERT INTO roles(name,permissions) VALUES($1,$2) ON CONFLICT(name) "
        "DO UPDATE SET permissions=excluded.permissions", body.name, sorted(set(body.permissions))))
    await audit(operator.id, "role_saved", client_ip(request), body.model_dump())
    return body


async def validate_role(operator, name):
    rights = await db.run(lambda c: c.fetchval("SELECT permissions FROM roles WHERE name=$1", name))
    if rights is None:
        raise HTTPException(422, "Роль не существует")
    if operator.role != "admin" and (name == "admin" or not set(rights) <= set(operator.permissions)):
        raise HTTPException(403, "Недостаточно прав для назначения роли")


@router.post("/users", status_code=201)
async def create_user(body: NewUser, request: Request, operator: Operator):
    await validate_role(operator, body.role)
    email = body.email.lower()
    try:
        await asyncio.to_thread(passwords.check, body.password, email)
    except passwords.WeakPassword as exc:
        raise HTTPException(422, str(exc)) from None
    hashed = await hash_password(body.password)
    row = await db.run(lambda c: c.fetchrow(
        "INSERT INTO users(email,password_hash,role) VALUES($1,$2,$3) ON CONFLICT DO NOTHING "
        "RETURNING id,email,role,blocked", email, hashed, body.role))
    if not row:
        raise HTTPException(409, "Email уже занят")
    await audit(operator.id, "user_created", client_ip(request), {"target": row["id"], "role": body.role})
    return dict(row)


@router.put("/users/{uid}")
async def assign(uid: int, body: Assignment, request: Request, operator: Operator):
    if uid == operator.id:
        raise HTTPException(403, "Нельзя менять собственную учётную запись")
    await validate_role(operator, body.role)
    row = await db.run(lambda c: c.fetchrow(
        "UPDATE users SET role=$1, blocked=$2, session_version=session_version+1 "
        "WHERE id=$3 AND ($4 OR role='user') RETURNING id,email,role,blocked",
        body.role, body.blocked, uid, operator.role == "admin"))
    if not row:
        raise HTTPException(404, "Пользователь не найден или недоступен")
    await audit(operator.id, "user_updated", client_ip(request), {"target": uid, **body.model_dump()})
    return dict(row)
