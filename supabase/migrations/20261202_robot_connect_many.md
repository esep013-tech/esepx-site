# 02.12.2026 — массовое подключение робота к нескольким фирмам
Применено в Supabase: public.robot_connect_info(p_robot) — мои фирмы с состоянием (on, status, can, cloud, sees);
public.robot_connect_many(p_robot, p_companies[], p_on) — по каждой фирме добавляет/убирает робота через set_firm_robots (те же права и требования), ошибки по фирмам — списком.
Кабинет: окно #rbm-dialog; вход — «Роботы фирмы» и строка группы фирм на главной.
